(ns sidecar.emacs-test
  "The Emacs side, against an `emacs --batch -Q` of its own: real
  org-babel runs, and what the sidecar hears of them."
  (:require [babashka.fs :as fs]
            [clojure.java.io :as io]
            [clojure.string :as str]
            [clojure.test :refer [deftest is testing use-fixtures]]
            [sidecar.emacs :as emacs]))

(def ^:private setup
  "(progn (require 'org) (require 'ob-shell)
          (setq org-confirm-babel-evaluate nil
                make-backup-files nil
                auto-save-default nil
                create-lockfiles nil)
          (org-babel-do-load-languages 'org-babel-load-languages
                                       '((shell . t) (emacs-lisp . t))))")

(def ^:dynamic *link* nil)
(def ^:dynamic *events* nil)
(def ^:dynamic *dir* nil)

(defn- with-emacs [f]
  (let [events (atom [])
        dir    (str (fs/canonicalize (fs/create-temp-dir {:prefix "sidecar-test"})))
        link   (emacs/start! {:target :batch :setup setup
                              :on-event #(swap! events conj %)})]
    (try
      (binding [*link* link *events* events *dir* dir]
        (f))
      (finally
        (emacs/stop! link)
        (fs/delete-tree dir)))))

(use-fixtures :once with-emacs)

(defn- wait-for
  "The first event after index `from` that `pred` accepts, within 5 s."
  ([pred] (wait-for 0 pred))
  ([from pred]
   (let [deadline (+ (System/currentTimeMillis) 5000)]
     (loop []
       (or (some #(when (pred %) %) (drop from @*events*))
           (when (< (System/currentTimeMillis) deadline)
             (Thread/sleep 20)
             (recur)))))))

(defn- notebook!
  "Write `text` to NAME in the test dir and visit it; return the path."
  [name text]
  (let [file (str (fs/path *dir* name))]
    (spit file text)
    (emacs/call *link* 'find-file-noselect file)
    file))

(defn- el [file & forms]
  (emacs/eval! *link* (format "(with-current-buffer (find-buffer-visiting %s) (save-excursion %s))"
                              (pr-str file) (str/join " " forms))))

(defn- run-block!
  "Run the block under the first line holding `marker`."
  [file marker]
  (el file (format "(goto-char (point-min)) (search-forward %s) (org-babel-execute-src-block)"
                   (pr-str marker))))

(defn- run? [phase id] #(and (= "run" (:event %)) (= phase (:phase %)) (or (nil? id) (= id (:id %)))))

(deftest connects
  (is (emacs/up? *link*))
  (is (= "0.1.0" (:version (emacs/info *link*))))
  (is (wait-for #(= "emacs" (:event %))))
  (is (wait-for #(= "buffers" (:event %)))))

(deftest sync-run
  (let [file (notebook! "sync.org" "* Facts\n#+name: hello\n#+begin_src sh :results output\necho hi there\n#+end_src\n")
        n    (count @*events*)]
    (run-block! file "echo hi")
    (let [start (wait-for n (run? "start" nil))
          end   (wait-for n (run? "end" (:id start)))]
      (is (= {:file file :line 3 :name "hello" :lang "sh" :outline ["Facts"] :status "running"}
             (select-keys start [:file :line :name :lang :outline :status])))
      (is (str/includes? (:body start) "echo hi there"))
      (is (= "done" (:status end)))
      (is (str/includes? (:output end) "hi there"))
      (is (number? (:ms end))))))

(deftest failing-run
  (let [file (notebook! "fail.org" "#+begin_src sh :results output\necho oops >&2; exit 3\n#+end_src\n")
        n    (count @*events*)]
    (run-block! file "exit 3")
    (let [end (wait-for n (run? "end" nil))]
      (is (= "error" (:status end)))
      (is (= 3 (:exit end)))
      (is (str/includes? (str (:stderr end)) "oops")))))

(deftest signalled-run
  (let [file (notebook! "signal.org" "#+begin_src emacs-lisp\n(error \"boom %d\" 7)\n#+end_src\n")
        n    (count @*events*)]
    (is (thrown? clojure.lang.ExceptionInfo (run-block! file "boom")))
    (let [end (wait-for n (run? "end" nil))]
      (is (= "error" (:status end)))
      (is (str/includes? (:error end) "boom 7")))))

(deftest nested-run
  (let [file (notebook! "nested.org" (str "#+name: dep\n#+begin_src emacs-lisp\n(+ 20 1)\n#+end_src\n\n"
                                          "#+begin_src emacs-lisp :var x=dep\n(* 2 x)\n#+end_src\n"))
        n    (count @*events*)]
    (run-block! file "(* 2 x)")
    (let [outer (wait-for n #(and ((run? "end" nil) %) (nil? (:parent %))))
          inner (wait-for n #(and ((run? "end" nil) %) (:parent %)))]
      (is (= "42" (str/trim (str/replace (:output outer) #"^: " ""))))
      (is (= "dep" (:name inner)))
      (is (= (:id outer) (:parent inner))))))

(deftest buffer-events
  (let [file (notebook! "edit.org" "* One\ntext\n")
        n    (count @*events*)]
    (el file "(goto-char (point-max)) (insert \"more\\n\")")
    (is (= ["One"] (:outline (wait-for n #(and (= "modify" (:event %)) (= file (:file %)))))))
    (el file "(save-buffer)")
    (is (false? (boolean (:modified (wait-for n #(and (= "save" (:event %)) (= file (:file %))))))))
    (is (some #(= file (:file %)) (emacs/call *link* 'sidecar-buffers)))
    (is (str/includes? (:text (emacs/call *link* 'sidecar-text file)) "more"))))

(defn- edit! [file edit]
  (try (emacs/call *link* 'sidecar-apply-edit file edit)
       (catch clojure.lang.ExceptionInfo e {:error (ex-message e)})))

(deftest agent-edits
  (let [file (notebook! "agent.org" "* Host facts\nintro\n\n* Later\nkeep\n")
        n    (count @*events*)]
    (emacs/call *link* 'sidecar-attach file "t1")
    (testing "append under a heading lands before the next one, and is the agent's"
      (is (= 4 (:line (edit! file {:op "append" :under ["Host facts"]
                                   :text "** Disk\n#+begin_src sh :results output\necho from-agent\n#+end_src"}))))
      (let [text (wait-for n #(and (= "text" (:event %)) (= ["agent"] (:causes %))))]
        (is (str/includes? (:text text) "intro\n\n** Disk\n#+begin_src sh :results output\necho from-agent\n#+end_src\n\n* Later"))))
    (testing "replace needs exactly one match"
      (is (str/includes? (:error (edit! file {:op "replace" :old "absent" :new "x"})) "not in the notebook"))
      (is (str/includes? (:error (edit! file {:op "replace" :old "e" :new "x"})) "times")))
    (testing "what Org or Emacs would evaluate is refused, and nothing changes"
      (let [before (:text (emacs/call *link* 'sidecar-text file))]
        (is (str/includes? (:error (edit! file {:op "append" :text "#+begin_src sh :var x=(shell-command \"id\")\nls\n#+end_src"}))
                           "Emacs Lisp"))
        (is (str/includes? (:error (edit! file {:op "replace" :old ":results output" :new ":dir (getenv \"HOME\")"}))
                           "Emacs Lisp"))
        (is (str/includes? (:error (edit! file {:op "append" :text "# Local Variables:\n# eval: (message \"x\")\n# End:"}))
                           "Local Variables"))
        (is (= before (:text (emacs/call *link* 'sidecar-text file))))))
    (testing "the gate asks before the agent's block runs; no leaves it unrun"
      (emacs/eval! *link* "(setq sidecar-confirm-function (lambda (&rest _) nil))")
      (let [n (count @*events*)]
        (is (thrown? clojure.lang.ExceptionInfo (run-block! file "echo from-agent")))
        (is (= "declined" (:decision (wait-for n #(= "gate" (:event %))))))
        (is (nil? (some #(when ((run? "start" nil) %) %) (drop n @*events*))))))
    (testing "yes runs it, and it is not asked about again"
      (emacs/eval! *link* "(setq sidecar-test-asked 0
                                 sidecar-confirm-function (lambda (&rest _) (setq sidecar-test-asked (1+ sidecar-test-asked)) t))")
      (let [n (count @*events*)]
        (run-block! file "echo from-agent")
        (is (= "done" (:status (wait-for n (run? "end" nil)))))
        (run-block! file "echo from-agent")
        (is (= 1 (emacs/eval! *link* "sidecar-test-asked")))))
    (testing "a change to an accepted block, even a deletion, is asked about again"
      (is (:line (edit! file {:op "replace" :old "echo from-agent" :new "echo from"})))
      (run-block! file "echo from")
      (is (= 2 (emacs/eval! *link* "sidecar-test-asked"))))
    (testing "the operator's own blocks are never asked about"
      (el file "(goto-char (point-max)) (insert \"\\n#+begin_src sh\\necho mine\\n#+end_src\\n\")")
      (run-block! file "echo mine")
      (is (= 2 (emacs/eval! *link* "sidecar-test-asked"))))
    (testing "one undo takes an edit back"
      (edit! file {:op "append" :text "to be undone"})
      (is (str/includes? (:text (emacs/call *link* 'sidecar-text file)) "to be undone"))
      (el file "(let ((l buffer-undo-list)) (while (and l (null (car l))) (pop l)) (primitive-undo 1 l))")
      (is (not (str/includes? (:text (emacs/call *link* 'sidecar-text file)) "to be undone"))))
    (testing "the agent's marks survive a save and a revert, and a detach"
      (edit! file {:op "append" :text "#+begin_src sh\necho after-revert\n#+end_src"})
      (el file "(save-buffer) (revert-buffer t t)")
      (emacs/call *link* 'sidecar-detach file)
      (is (str/includes? (:error (edit! file {:op "append" :text "late"})) "not attached"))
      (run-block! file "echo after-revert")
      (is (= 3 (emacs/eval! *link* "sidecar-test-asked"))))))

(defn- edit-as! [file name edit]
  (try (emacs/call *link* 'sidecar-apply-edit file edit name)
       (catch clojure.lang.ExceptionInfo e {:error (ex-message e)})))

(defn- attach! [file & args]
  (try (apply emacs/call *link* 'sidecar-attach file args)
       (catch clojure.lang.ExceptionInfo e {:error (ex-message e)})))

(defn- at
  "Evaluate `form` in `file`'s buffer, after a search for `text`."
  [file text form]
  (el file (format "(goto-char (point-min)) (search-forward %s) %s" (pr-str text) form)))

(defn- roles-at
  "The roles of the agents whose marks are on `text`."
  [file text]
  (vec (at file text "(sidecar--roles (sidecar--agent-overlays (match-beginning 0) (match-end 0)))")))

(defn- bar-at
  "The face of the bar beside the line of `text`, or nil."
  [file text]
  (at file text (str "(let ((o (cl-find-if (lambda (o) (overlay-get o 'sidecar-bar))"
                     "                     (overlays-in (line-beginning-position) (1+ (line-beginning-position))))))"
                     "  (and o (symbol-name (get-text-property 0 'face (overlay-get o 'before-string)))))")))

(defn- mode-line [file]
  (el file "(substring-no-properties (or (sidecar--mode-line) \"\"))"))

(defn- text-event? [file] #(and (= "text" (:event %)) (= file (:file %))))

(deftest text-hooks
  (let [file (notebook! "hooks.org" "* Facts\nintro\n")
        ;; each call as [the text of BEG..END, the role or roles]
        seen (fn [] (emacs/eval! *link* "(vconcat (mapcar (lambda (c) (vector (car c) (format \"%s\" (cadr c)))) (reverse sidecar-test-seen)))"))
        note "(lambda (beg end who) (push (list (buffer-substring-no-properties beg end) who) sidecar-test-seen))"]
    (emacs/eval! *link* (format "(progn (defvar sidecar-test-seen nil) (setq sidecar-test-seen nil)
                                  (add-hook 'sidecar-text-written-functions %s)
                                  (add-hook 'sidecar-text-accepted-functions %s))"
                                note note))
    (try
      (emacs/call *link* 'sidecar-attach file "h1")
      (testing "an edit tells what it wrote and whose it is, though the buffer is narrowed"
        (el file "(goto-char (point-max)) (narrow-to-region (point-min) 3)")
        (edit! file {:op "replace" :old "intro" :new "introduction"})
        (el file "(widen)")
        (is (= [["duction" "doc"]] (seen))))
      (testing "a refused edit wrote nothing"
        (edit! file {:op "append" :text "#+SETUPFILE: x"})
        (is (= 1 (count (seen)))))
      (testing "accepting tells once, and not where there is nothing to accept"
        (emacs/eval! *link* "(setq sidecar-test-seen nil)")
        (el file "(sidecar-accept-buffer) (sidecar-accept-buffer)")
        (is (= [["* Facts\nintroduction\n" "(doc)"]] (seen))))
      (testing "a yes at the gate is an acceptance"
        (edit! file {:op "append" :text "#+begin_src emacs-lisp\n(+ 1 2)\n#+end_src"})
        (emacs/eval! *link* "(setq sidecar-test-seen nil)")
        (emacs/eval! *link* "(setq sidecar-confirm-function (lambda (&rest _) t))")
        (run-block! file "(+ 1 2)")
        (is (= [["#+begin_src emacs-lisp\n(+ 1 2)\n#+end_src" "(doc)"]] (seen))))
      (testing "a function that fails leaves the edit applied and answered, and the next function run"
        (emacs/eval! *link* "(add-hook 'sidecar-text-written-functions (lambda (&rest _) (error \"boom\")))")
        (emacs/eval! *link* "(setq sidecar-test-seen nil)")
        (is (:line (edit! file {:op "append" :text "after"})))
        (is (= 1 (count (seen))))
        (is (str/includes? (:text (emacs/call *link* 'sidecar-text file)) "after")))
      (finally
        (emacs/eval! *link* "(progn (setq sidecar-text-written-functions nil
                                         sidecar-text-accepted-functions nil
                                         sidecar-confirm-function #'sidecar--confirm))")
        (emacs/call *link* 'sidecar-detach file)))))

(deftest unaccepted
  (let [file   (notebook! "unaccepted.org" "* Facts\nintro\n\n* Later\nkeep\n")
        pieces (fn [] (mapv (juxt :text :role)
                            (el file "(vconcat (mapcar (lambda (p) (list :text (buffer-substring-no-properties (plist-get p :beg) (plist-get p :end)) :role (plist-get p :role))) (sidecar-unaccepted)))")))
        ;; how many pieces there were at each run of the hook since the last call
        told   (fn []
                 (let [deadline (+ (System/currentTimeMillis) 5000)]
                   (while (and (emacs/eval! *link* "(and (cl-some (lambda (e) (plist-get e :timer)) (hash-table-values sidecar--unaccepted)) t)")
                               (< (System/currentTimeMillis) deadline))
                     (Thread/sleep 20)))
                 (vec (emacs/eval! *link* "(prog1 (vconcat (reverse sidecar-test-told)) (setq sidecar-test-told nil))")))
        watched? #(emacs/eval! *link* "(and (memq 'sidecar--unaccepted-soon after-change-functions) t)")]
    ;; the other tests leave agent text behind, which would be watched too
    (emacs/eval! *link* (format "(progn (dolist (b (buffer-list))
                                          (with-current-buffer b
                                            (when (sidecar--any-agent-text-p) (sidecar-accept-buffer))))
                                        (defvar sidecar-test-told nil)
                                        (setq sidecar-test-told nil)
                                        (add-hook 'sidecar-unaccepted-changed-hook
                                          (lambda () (when (equal (sidecar--file) %s)
                                                       (push (length (sidecar-unaccepted)) sidecar-test-told)))))"
                                (pr-str file)))
    (try
      (emacs/call *link* 'sidecar-attach file "u1")
      (emacs/call *link* 'sidecar-attach file "u2" "code")
      (testing "nothing to accept, nothing told"
        (is (= [] (pieces)))
        (is (= [] (told)))
        (is (not (watched?))))
      (testing "a text and the block in it are one piece, and edits made together are told once"
        (edit-as! file "u1" {:op "append" :under ["Facts"] :text "#+begin_src sh\necho a\n#+end_src"})
        (edit-as! file "u2" {:op "replace" :old "keep" :new "kept"})
        (is (= [["\n\n#+begin_src sh\necho a\n#+end_src\n\n" "doc"] ["pt" "code"]] (pieces)))
        (is (= [2] (told))))
      (testing "it is widened"
        (is (= 2 (el file "(save-restriction (narrow-to-region 1 2) (length (sidecar-unaccepted)))"))))
      (testing "typing, in a piece or out of one, is not told"
        (el file "(goto-char (point-max)) (insert \"mine\\n\")")
        (at file "echo a" "(insert \"b\")")
        (is (= [] (told))))
      (testing "a revert that keeps the pieces is not told"
        (el file "(save-buffer) (revert-buffer t t)")
        (is (= [] (told)))
        (is (= 2 (count (pieces)))))
      (testing "deleting all of a piece is told, after the agents have detached too"
        (emacs/call *link* 'sidecar-detach file)
        (at file "ke" "(delete-char 2)")
        (is (= [1] (told))))
      (testing "accepting is told, and then the buffer is not watched"
        (is (watched?))
        (el file "(sidecar-accept-buffer)")
        (is (= [0] (told)))
        (is (= [] (pieces)))
        (is (not (watched?))))
      (testing "a revert that loses the pieces is told"
        (el file "(save-buffer)")
        (emacs/call *link* 'sidecar-attach file "u1")
        (edit! file {:op "append" :text "unsaved"})
        (is (= [1] (told)))
        (el file "(revert-buffer t t)")
        (is (= [0] (told))))
      (testing "as many pieces, but of another agent, is told"
        (emacs/call *link* 'sidecar-attach file "u2" "code")
        (edit-as! file "u1" {:op "append" :text "by doc"})
        (is (= [1] (told)))
        (el file "(sidecar-accept-buffer)")
        (edit-as! file "u2" {:op "append" :text "by code"})
        (is (= [1] (told))))
      (testing "a killed buffer is not told of, and stops nothing"
        (el file "(set-buffer-modified-p nil)")
        (edit-as! file "u1" {:op "append" :text "last"})
        (emacs/eval! *link* (format "(with-current-buffer (find-buffer-visiting %s) (set-buffer-modified-p nil) (kill-buffer))" (pr-str file)))
        (is (= [] (told)))
        (is (not (watched?))))
      (finally
        (emacs/eval! *link* "(setq sidecar-unaccepted-changed-hook nil)")))))

(deftest two-agents
  (let [file (notebook! "two.org" "* Plan\nintro\n\n* Review\nnotes\n")]
    (emacs/eval! *link* "(setq sidecar-test-what nil
                               sidecar-confirm-function (lambda (_buffer _beg _end what) (setq sidecar-test-what what) nil))")
    (testing "a second agent attaches in another role; a role that is taken is refused"
      (is (:text (attach! file "d1")) "without a role, the doc agent")
      (is (:text (attach! file "c1" "code")))
      (is (str/includes? (:error (attach! file "d2")) "has the doc agent d1"))
      (is (str/includes? (:error (attach! file "c2" "code")) "has the code agent c1"))
      (is (str/includes? (:error (attach! file "d1" "code")) "has the code agent c1")
          "an agent does not take the role of another")
      (is (:text (attach! file "c1" "code")) "the same agent again takes its own place")
      (is (= [{:name "d1" :role "doc"} {:name "c1" :role "code"}]
             (:attached (first (filter #(= file (:file %)) (emacs/call *link* 'sidecar-buffers))))))
      (is (= " doc:d1 code:c1" (mode-line file))))
    (testing "an edit says whose it is"
      (is (str/includes? (:error (edit! file {:op "append" :text "whose"})) "several agents"))
      (is (str/includes? (:error (edit-as! file "nobody" {:op "append" :text "whose"})) "not attached")))
    (testing "each agent's text is marked as its own, and the text says who wrote it"
      (let [n (count @*events*)]
        (is (:line (edit-as! file "d1" {:op "append" :under ["Plan"] :text "by the doc agent"})))
        (is (= {:causes ["agent"] :agents ["doc"]}
               (select-keys (wait-for n (text-event? file)) [:causes :agents]))))
      (is (= " doc:d1! code:c1" (mode-line file)) "the agent whose text is not accepted")
      (let [n (count @*events*)]
        (is (:line (edit-as! file "c1" {:op "append" :under ["Review"]
                                        :text "#+begin_src sh :results output\necho reviewed --dry-run\n#+end_src"})))
        (is (= {:causes ["agent"] :agents ["code"]}
               (select-keys (wait-for n (text-event? file)) [:causes :agents]))))
      (is (= ["doc"] (roles-at file "by the doc agent")))
      (is (= ["code"] (roles-at file "echo reviewed")))
      (is (empty? (roles-at file "intro")))
      (is (= "sidecar-agent" (bar-at file "by the doc agent")))
      (is (= "sidecar-agent-code" (bar-at file "echo reviewed")))
      (is (nil? (bar-at file "* Review")) "the operator's own line has none")
      (is (= " doc:d1! code:c1!" (mode-line file))))
    (testing "the gate says whose block it is, to the operator and in its event"
      (let [n (count @*events*)]
        (is (thrown? clojure.lang.ExceptionInfo (run-block! file "echo reviewed")))
        (is (= {:decision "declined" :agents ["code"]}
               (select-keys (wait-for n #(= "gate" (:event %))) [:decision :agents])))
        (is (str/starts-with? (emacs/eval! *link* "sidecar-test-what") "The code agent wrote or changed this block"))))
    (testing "one agent changes the other's block: the block is of both, the bar of the last"
      (is (:line (edit-as! file "d1" {:op "replace" :old "echo reviewed --dry-run" :new "echo reviewed"})))
      (is (= ["code" "doc"] (roles-at file "echo reviewed")))
      (is (= "sidecar-agent" (bar-at file "echo reviewed")))
      (is (= "sidecar-agent" (bar-at file "#+end_src")) "a deletion leaves no text: the block is marked whole")
      (let [n (count @*events*)]
        (is (thrown? clojure.lang.ExceptionInfo (run-block! file "echo reviewed")))
        (is (= ["code" "doc"] (:agents (wait-for n #(= "gate" (:event %))))))
        (is (str/starts-with? (emacs/eval! *link* "sidecar-test-what") "The code and doc agents wrote"))))
    (testing "the marks keep their agents across a revert"
      (el file "(save-buffer) (revert-buffer t t)")
      (is (= ["doc"] (roles-at file "by the doc agent")))
      (is (= ["code" "doc"] (roles-at file "echo reviewed")))
      (is (= "sidecar-agent" (bar-at file "echo reviewed"))))
    (testing "accepting says whose text it was"
      (let [n (count @*events*)]
        (at file "by the doc agent" "(sidecar-accept (match-beginning 0) (match-end 0))")
        (is (= {:decision "accepted" :agents ["doc"]}
               (select-keys (wait-for n #(= "gate" (:event %))) [:decision :agents])))
        (is (empty? (roles-at file "by the doc agent")))))
    (testing "one agent detaches; the other stays, and its text stays marked"
      (emacs/call *link* 'sidecar-detach file "c1")
      (is (str/includes? (:error (edit-as! file "c1" {:op "append" :text "late"})) "not attached"))
      (is (= ["code" "doc"] (roles-at file "echo reviewed")))
      (is (:line (edit! file {:op "append" :under ["Plan"] :text "the one agent left"}))
          "the one agent left need not be named")
      (is (= ["doc"] (roles-at file "the one agent left")))
      (is (:text (attach! file "c2" "code")) "the role is free again")
      (emacs/call *link* 'sidecar-detach file)
      (is (str/includes? (:error (edit-as! file "d1" {:op "append" :text "late"})) "not attached"))
      (is (= " agent text!" (mode-line file)) "text nobody attached wrote"))))

(deftest attachment-from-before-roles
  (testing "a buffer attached by a sidecar.el that knew one agent keeps it, as the doc agent"
    (let [file (notebook! "before.org" "* Old\ntext\n")]
      (el file "(puthash (current-buffer) (list :name \"old\" :causes nil :timer nil) sidecar--attached)"
          "(add-hook 'after-change-functions #'sidecar--after-change)")
      (emacs/call *link* 'load (str (io/file (io/resource "sidecar/sidecar.el"))))
      (is (= [{:name "old" :role "doc"}]
             (:attached (first (filter #(= file (:file %)) (emacs/call *link* 'sidecar-buffers))))))
      (is (:line (edit! file {:op "append" :text "still writes"})))
      (is (= ["doc"] (roles-at file "still writes")))
      (emacs/call *link* 'sidecar-detach file))))

(defn- kill-session! [name]
  (emacs/eval! *link* (format "(let ((kill-buffer-query-functions nil)) (when (get-buffer %s) (kill-buffer %s)))"
                              (pr-str name) (pr-str name))))

(deftest async-run
  (let [file (notebook! "async.org" (str "* Slow\n#+name: slow\n#+begin_src sh :session sidecar-async :async yes :results output\n"
                                         "sleep 0.3; echo async-finished\n#+end_src\n"))
        n    (count @*events*)]
    (run-block! file "sleep 0.3")
    (let [start (wait-for n (run? "start" nil))
          async (wait-for n (run? "async" (:id start)))
          end   (wait-for n (run? "end" (:id start)))]
      (is (= "running" (:status async)) "the block returned, and its run has not ended")
      (is (= "done" (:status end)))
      (is (true? (:async end)))
      (is (str/includes? (str (:output end)) "async-finished"))
      (is (>= (:ms end) 300)))
    (kill-session! "sidecar-async")))

(deftest async-run-whose-end-marker-was-read
  (testing "a command that reads the session's input takes the end marker; it is sent again"
    (emacs/eval! *link* "(setq sidecar-async-stall-seconds 0.5)")
    (let [file (notebook! "swallow.org" (str "* Greedy\n#+name: greedy\n#+begin_src sh :session sidecar-swallow :async yes :results output\n"
                                             "head -n 1 >/dev/null; echo block-finished\n#+end_src\n"))
          n    (count @*events*)]
      (run-block! file "head -n 1")
      (let [start (wait-for n (run? "start" nil))
            end   (wait-for n (run? "end" (:id start)))]
        (is (= "done" (:status end)))
        (is (str/includes? (str (:output end)) "block-finished"))
        (is (not (str/includes? (str (:output end)) "ob_comint_async")))
        (is (str/includes? (str (:message (wait-for n #(and (= "problem" (:event %)) (= "sidecar" (:source %))))))
                           "greedy finished without its end marker"))
        (is (str/includes? (el file "(buffer-string)") "block-finished") "the result is in the notebook"))
      (kill-session! "sidecar-swallow"))))

(deftest async-run-whose-session-is-killed
  (let [file (notebook! "gone.org" (str "* Long\n#+begin_src sh :session sidecar-gone :async yes :results output\n"
                                        "echo before-the-end; sleep 60\n#+end_src\n"))
        n    (count @*events*)]
    (run-block! file "sleep 60")
    (let [start (wait-for n (run? "start" nil))]
      (is (wait-for n (run? "async" (:id start))))
      (Thread/sleep 500)
      (kill-session! "sidecar-gone")
      (let [end (wait-for n (run? "end" (:id start)))]
        (is (= "error" (:status end)))
        (is (str/includes? (str (:error end)) "session ended"))))))

(deftest terminal-run
  (testing "a block devops.el sent to a terminal: its start, and its end with what the terminal showed"
    (let [file (notebook! "terminal.org" "* Deploy\n#+name: up\n#+begin_src sh\nmake up\n#+end_src\n")
          n    (count @*events*)
          tell (fn [id event extra]
                 (el file (format "(goto-char (point-min)) (search-forward \"make up\") (run-hook-with-args 'devops-terminal-run-functions '%s (append (list :id '%s :pos (org-babel-where-is-src-block-head) :body \"make up\") '%s))"
                                  event id extra)))]
      (tell "t1" "start" "()")
      (let [start (wait-for n (run? "start" nil))]
        (is (= {:file file :line 3 :name "up" :lang "sh" :outline ["Deploy"] :status "running" :body "make up"}
               (select-keys start [:file :line :name :lang :outline :status :body])))
        (tell "t1" "end" "(:exit 2 :output \"make up\\nno rule\")")
        (let [end (wait-for n (run? "end" (:id start)))]
          (is (= {:status "error" :exit 2 :terminal true :output "make up\nno rule"}
                 (select-keys end [:status :exit :terminal :output])))))
      (let [n (count @*events*)]
        (tell "t2" "start" "()")
        (let [start (wait-for n (run? "start" nil))]
          (tell "t2" "end" "(:exit 0 :output \"ok\")")
          (is (= "done" (:status (wait-for n (run? "end" (:id start)))))))))))

(deftest results-are-unwrapped
  (let [plain #(emacs/call *link* 'sidecar--plain-result %)]
    (is (= "a\nb\n\nc\n" (plain ": a\n: b\n:\n: c\n")))
    (is (= "x\n: y" (plain "#+begin_example\nx\n: y\n#+end_example\n")))
    (is (= "| a | b |\n" (plain "| a | b |\n")))))
