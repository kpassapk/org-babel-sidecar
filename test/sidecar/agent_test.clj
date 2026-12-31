(ns sidecar.agent-test
  "An attachment end to end, without a container: a batch Emacs, the
  manager, and the agent's commands run against the same directories."
  (:require [babashka.fs :as fs]
            [cheshire.core :as json]
            [clojure.string :as str]
            [clojure.test :refer [deftest is testing]]
            [sidecar.agent :as agent]
            [sidecar.box :as box]
            [sidecar.emacs :as emacs]
            [sidecar.feed :as feed]))

(def ^:private setup
  "(progn (require 'org) (require 'ob-shell)
          (setq org-confirm-babel-evaluate nil make-backup-files nil
                auto-save-default nil create-lockfiles nil
                sidecar-confirm-function (lambda (&rest _) t))
          (org-babel-do-load-languages 'org-babel-load-languages '((shell . t))))")

(defn- box!
  "Run an agent command; return {:exit :out}."
  [dirs stdin & args]
  (let [out (java.io.StringWriter.)
        err (java.io.StringWriter.)
        exit (binding [*out* out *err* err *in* (java.io.StringReader. (or stdin ""))]
               (box/run (concat ["--feed" (:feed dirs) "--outbox" (:outbox dirs)] args)))]
    {:exit exit :out (str/trim (str out err))}))

(defn- wait [f]
  (let [deadline (+ (System/currentTimeMillis) 5000)]
    (loop [] (or (f) (when (< (System/currentTimeMillis) deadline) (Thread/sleep 30) (recur))))))

(deftest attachment
  (let [dir    (str (fs/canonicalize (fs/create-temp-dir {:prefix "sidecar-agent"})))
        file   (str (fs/path dir "20261113T114426--host-facts__ops.org"))
        _      (spit file "#+TITLE: Host facts\n* Facts\nintro\n")
        events (atom [])
        mgr    (atom nil)
        link   (emacs/start! {:target :batch :setup setup
                              :on-event (fn [e]
                                          (swap! events conj e)
                                          (when @mgr (agent/handle-event! @mgr e)))})]
    (try
      (reset! mgr (agent/start-polling!
                   (agent/manager link (fn [e] (swap! events conj e)) {:root (str (fs/path dir "agents"))})))
      (let [att  (agent/attach! @mgr file {:box? false})
            dirs {:feed (:feed att) :outbox (:outbox att)}]
        (is (= "host-facts" (:name att)))
        (testing "the agent finds the notebook's text"
          (let [path (:out (box! dirs nil "notebook"))]
            (is (str/ends-with? path "20261113T114426--host-facts__ops.org"))
            (is (str/includes? (slurp path) "intro"))))
        (testing "an append is applied in Emacs, and the mirror follows"
          (let [r (box! dirs "** OS\n#+name: os\n#+begin_src sh :results output\necho os-is-test\n#+end_src\n"
                        "append" "--under" "Facts")]
            (is (= 0 (:exit r)) (:out r))
            (is (re-find #"applied at line \d+" (:out r))))
          (is (wait #(str/includes? (slurp (:out (box! dirs nil "notebook"))) "echo os-is-test"))))
        (testing "a refused edit says why, with exit 1"
          (let [r (box! dirs "x" "replace" "--old" "no such text")]
            (is (= 1 (:exit r)))
            (is (str/includes? (:out r) "refused: the old text is not in the notebook"))))
        (testing "the operator runs the block; the agent is woken with the run, and reads it"
          (emacs/eval! link (format "(with-current-buffer (find-buffer-visiting %s) (goto-char (point-min)) (search-forward \"echo os-is\") (org-babel-execute-src-block))"
                                    (pr-str file)))
          (let [seen (wait #(let [r (box! dirs nil "follow" "--wake" "--once")]
                              (when (str/includes? (:out r) "run done") (:out r))))
                [_ seq id] (re-find #"(?m)^(\d+) run done \S+:\d+ ([0-9a-f]+) #os \[Facts / OS\]" (str seen))]
            (is id seen)
            (is (not (str/includes? (str seen) "change agent")) "its own edit is not news")
            (let [out (box! dirs nil "output" id)]
              (is (str/includes? (:out out) "os-is-test"))
              (is (str/includes? (:out out) "status: done")))
            (testing "ack moves the cursor, and the host sees it"
              (is (= (str "acked " seq) (:out (box! dirs nil "ack" seq))))
              (is (wait #(some-> (:behind (last (filter (fn [e] (= "agent" (:event e))) @events))) zero?))
                  "the change the result itself made is not behind"))))
        (testing "an edit by the operator is in the feed, under its heading, and does not wake the agent"
          (box! dirs nil "ack" (str (:seq @(:feed (first (agent/agents @mgr))))))
          (emacs/eval! link (format "(with-current-buffer (find-buffer-visiting %s) (goto-char (point-min)) (search-forward \"intro\") (insert \" by hand\"))"
                                    (pr-str file)))
          (is (wait #(re-find #"change \S*operator\S* .*\[Facts\]" (:out (box! dirs nil "follow" "--once"))))
              (slurp (str (fs/path (:feed dirs) "events.jsonl"))))
          (is (= "" (str/trim (:out (box! dirs nil "follow" "--wake" "--once"))))))
        (testing "nothing unsafe is taken from the outbox"
          (fs/create-sym-link (fs/path (:outbox dirs) "edits" "evil.json") "/etc/passwd")
          (spit (str (fs/path (:outbox dirs) "edits" "bad.json")) "not json")
          (is (wait #(and (feed/read-json (fs/path (:feed dirs) "replies" "evil.json"))
                          (feed/read-json (fs/path (:feed dirs) "replies" "bad.json")))))
          (is (= "the edit is not a regular file"
                 (:error (feed/read-json (fs/path (:feed dirs) "replies" "evil.json"))))))
        (testing "detach is said in the feed, and edits stop"
          (agent/detach! @mgr "host-facts")
          (is (false? (:attached (feed/read-json (fs/path (:feed dirs) "status.json")))))
          (is (str/includes? (:out (box! dirs "late" "append")) "not attached"))
          (is (str/includes? (:out (box! dirs nil "follow" "--once")) "! detached"))))
      (finally
        (some-> @mgr agent/stop!)
        (emacs/stop! link)
        (fs/delete-tree dir)))))

(deftest two-agents
  (let [dir     (str (fs/canonicalize (fs/create-temp-dir {:prefix "sidecar-two"})))
        file    (str (fs/path dir "review.org"))
        _       (spit file "* Plan\nintro\n\n* Review\nnotes\n")
        events  (atom [])
        mgrs    (atom [])
        ;; every sidecar hears every event of the Emacs it is attached to
        link    (emacs/start! {:target :batch :setup setup
                               :on-event (fn [e]
                                           (swap! events conj e)
                                           (doseq [m @mgrs] (agent/handle-event! m e)))})
        manager (fn [root]
                  (let [m (agent/start-polling!
                           (agent/manager link (fn [e] (swap! events conj e)) {:root (str (fs/path dir root))}))]
                    (swap! mgrs conj m)
                    m))
        dirs    (fn [a] {:feed (:feed a) :outbox (:outbox a)})
        wake    (fn [a] (:out (box! (dirs a) nil "follow" "--wake" "--once")))
        raw     (fn [a] (:out (box! (dirs a) nil "follow" "--once")))
        status  (fn [a] (json/parse-string (:out (box! (dirs a) nil "status")) true))
        ack!    (fn [a] (box! (dirs a) nil "ack" (str (:seq (status a)))))
        exec!   (fn [marker]
                  (emacs/eval! link (format "(with-current-buffer (find-buffer-visiting %s) (goto-char (point-min)) (search-forward %s) (org-babel-execute-src-block))"
                                            (pr-str file) (pr-str marker))))]
    (try
      (let [one   (manager "one")
            other (manager "other")
            doc   (agent/attach! one file {:box? false})
            code  (agent/attach! one file {:box? false :role "code"})]
        (testing "each has its name, its role, and a feed and an outbox of its own"
          (is (= ["review" "doc"] ((juxt :name :role) doc)))
          (is (= ["review-code" "code"] ((juxt :name :role) code)))
          (is (= 4 (count (distinct (mapcat (juxt :feed :outbox) [doc code])))))
          (is (= "code" (:role (status code))))
          (is (str/includes? (slurp (:out (box! (dirs code) nil "notebook"))) "intro")))
        (testing "a role is taken once: in this sidecar, and by the agent of another"
          (is (thrown-with-msg? clojure.lang.ExceptionInfo #"This notebook has the doc agent review"
                                (agent/attach! one file {:box? false})))
          (is (thrown-with-msg? clojure.lang.ExceptionInfo #"An agent named review-code is attached already"
                                (agent/attach! one file {:box? false :role "review" :name "review-code"})))
          (is (thrown-with-msg? clojure.lang.ExceptionInfo #"has the code agent review-code"
                                (agent/attach! other file {:box? false :role "code" :name "theirs"})))
          (is (thrown-with-msg? clojure.lang.ExceptionInfo #"role is lower-case"
                                (agent/attach! one file {:box? false :role "Code Review"}))))
        (testing "what one agent writes is news to the other, and not to itself"
          (let [r (box! (dirs code) "** Findings\nby the code agent\n" "append" "--under" "Review")]
            (is (= 0 (:exit r)) (:out r)))
          (is (wait #(re-find #"change agent:code .*\[Review / Findings\]" (wake doc))) (raw doc))
          (is (wait #(re-find #"(?m)^\d+ change agent " (raw code))) (raw code))
          (is (not (str/includes? (wake code) "change")))
          (is (str/includes? (slurp (:out (box! (dirs doc) nil "notebook"))) "by the code agent")))
        (testing "a run is in both feeds, and each agent has its own cursor"
          (is (= 0 (:exit (box! (dirs doc) "#+name: hello\n#+begin_src sh :results output\necho hello-both\n#+end_src\n"
                                "append" "--under" "Plan"))))
          (exec! "echo hello-both")
          (doseq [a [doc code]]
            (let [seen   (wait #(re-find #"(?m)^\d+ run done \S+ ([0-9a-f]+) #hello \[Plan\]" (wake a)))]
              (is seen (raw a))
              (is (str/includes? (:out (box! (dirs a) nil "output" (second seen))) "hello-both"))))
          (ack! doc)
          (is (zero? (:behind (status doc))))
          (is (pos? (:behind (status code))) "what the doc agent acked, the code agent has not"))
        (testing "a block of the code agent's that the operator does not run is the code agent's to know"
          (emacs/eval! link "(setq sidecar-confirm-function (lambda (&rest _) nil))")
          (is (= 0 (:exit (box! (dirs code) "#+begin_src sh :results output\necho from-code\n#+end_src\n"
                                "append" "--under" "Review / Findings"))))
          (is (thrown? clojure.lang.ExceptionInfo (exec! "echo from-code")))
          (is (wait #(re-find #"(?m)^\d+ gate declined review.org:\d+$" (wake code))) (raw code))
          (is (wait #(re-find #"(?m)^\d+ gate declined review.org:\d+ agent:code$" (raw doc))) (raw doc))
          (is (not (str/includes? (wake doc) "gate")))
          (emacs/eval! link "(setq sidecar-confirm-function (lambda (&rest _) t))"))
        (testing "an agent of another sidecar, in a third role"
          (let [theirs (agent/attach! other file {:box? false :role "review" :name "theirs"})]
            (is (= 0 (:exit (box! (dirs theirs) "by the agent of another sidecar\n" "append" "--under" "Plan"))))
            (is (wait #(re-find #"change agent:review \[Plan\]" (wake doc))) (raw doc))
            (is (wait #(re-find #"change agent:review \[Plan\]" (wake code))) (raw code))
            (is (wait #(re-find #"(?m)^\d+ change agent \[Plan\]" (raw theirs))) (raw theirs))))
        (testing "one detaches; the others go on"
          (agent/detach! one "review-code")
          (is (false? (:attached (status code))))
          (is (str/includes? (:out (box! (dirs code) "late" "append")) "not attached"))
          (let [r (box! (dirs doc) "still here\n" "append" "--under" "Plan")]
            (is (= 0 (:exit r)) (:out r)))
          (is (= ["review" "theirs"] (sort (map :name (mapcat agent/agents @mgrs)))))))
      (finally
        (run! agent/stop! @mgrs)
        (emacs/stop! link)
        (fs/delete-tree dir)))))

(deftest results-only
  (let [dir   (str (fs/canonicalize (fs/create-temp-dir {:prefix "sidecar-result"})))
        file  (str (fs/path dir "task.org"))
        start (str "* Task\n"
                   "** Review\n:PROPERTIES:\n:CUSTOM_ID: review\n:END:\n\n"
                   ":AGENT:\nFirst pass\n:END:\n\n"
                   "#+begin_example\n:AGENT:\nquoted\n:END:\n#+end_example\n"
                   "*** Sub\n:AGENT:\nnot the review's\n:END:\n"
                   "** Code\n:PROPERTIES:\n:CUSTOM_ID: code\n:END:\n:AGENT:\nWrite it\n:END:")
        _     (spit file start)
        mgr   (atom nil)
        link  (emacs/start! {:target :batch :setup setup
                             :on-event (fn [e] (some-> @mgr (agent/handle-event! e)))})]
    (try
      (reset! mgr (agent/start-polling!
                   (agent/manager link (fn [_]) {:root (str (fs/path dir "agents"))})))
      (let [att    (agent/attach! @mgr file {:box? false :role "code" :result-only true})
            dirs   {:feed (:feed att) :outbox (:outbox att)}
            text   #(:text (emacs/call link 'sidecar-text file))
            result (fn [id body] (box! dirs body "result" "--id" id))
            after-drawer #(str/replace start "First pass\n:END:\n" (str "First pass\n:END:\n" %))
            in-buffer (fn [code]
                        (emacs/eval! link (format "(with-current-buffer (find-buffer-visiting %s) (goto-char (point-min)) %s)"
                                                  (pr-str file) code)))]
        (testing "the feed says what the agent may write"
          (is (= "result" (:write (json/parse-string (:out (box! dirs nil "status")) true)))))
        (testing "append and replace are refused, and change nothing"
          (doseq [r [(box! dirs "more" "append")
                     (box! dirs "more" "append" "--under" "Task / Review")
                     (box! dirs nil "replace" "--old" "First pass" "--new" "Skip it")]]
            (is (= 1 (:exit r)))
            (is (str/includes? (:out r) "writes results only")))
          (is (= start (text))))
        (testing "a result goes right after the heading's own drawer, as it is"
          (let [r (result "review" "Two problems.\n")]
            (is (= 0 (:exit r)) (:out r)))
          (is (= (after-drawer "Two problems.\n") (text))))
        (testing "the next one replaces it, and keeps the operator's text around it"
          (in-buffer "(search-forward \"Two problems\") (beginning-of-line) (insert \"mine\\n\")")
          (is (= 0 (:exit (result "review" "#+begin_src sh\necho ok\n#+end_src"))))
          (is (= (after-drawer "mine\n#+begin_src sh\necho ok\n#+end_src\n") (text))))
        (testing "its headings go below the heading, and are replaced with it"
          (is (= 0 (:exit (result "review" "* Result\nFine.\n** Detail\n:AGENT:\nmine\n:END:\n"))))
          (is (= (after-drawer "mine\n*** Result\nFine.\n**** Detail\n:AGENT:\nmine\n:END:\n") (text)))
          (is (= 0 (:exit (result "review" "**** Result\nDeep enough.\n"))))
          (is (= (after-drawer "mine\n**** Result\nDeep enough.\n") (text))))
        (testing "a drawer in a result is not the heading's"
          (is (= 0 (:exit (result "review" ":AGENT:\nquoted\n:END:\n"))))
          (is (= 0 (:exit (result "review" "Checked.\n"))))
          (is (= (after-drawer "mine\nChecked.\n") (text))))
        (testing "one the operator changed stays, and the next goes right after the drawer"
          (in-buffer "(search-forward \"Checked\") (insert \" twice\")")
          (is (= 0 (:exit (result "review" "Again.\n"))))
          (is (= (after-drawer "Again.\n\nmine\nChecked twice.\n") (text))))
        (testing "one the operator accepted stays, also when only in part"
          (in-buffer "(search-forward \"Again\") (sidecar-accept (- (point) 2) (point))")
          (is (= 0 (:exit (result "review" "Third.\n"))))
          (is (= (after-drawer "Third.\n\nAgain.\n\nmine\nChecked twice.\n") (text))))
        (testing "a drawer on the last line, with no newline after it"
          (doseq [body ["Done." "Done again."]]
            (is (= 0 (:exit (result "code" body))))
            (is (str/ends-with? (text) (str "Write it\n:END:\n" body "\n")))))
        (testing "what no edit may write, a result may not either"
          (let [before (text)
                r      (result "review" "#+begin_src sh :var x=(shell-command \"id\")\n#+end_src")]
            (is (= 1 (:exit r)))
            (is (str/starts-with? (:out r) "refused:") (:out r))
            (is (= before (text)))))
        (testing "a heading that is not there, or has no drawer, gets nothing"
          (is (str/includes? (:out (result "nope" "x")) "no heading has the CUSTOM_ID nope"))
          (emacs/eval! link (format "(with-current-buffer (find-buffer-visiting %s) (goto-char (point-max)) (insert \"** Bare\\n:PROPERTIES:\\n:CUSTOM_ID: bare\\n:END:\\n\"))"
                                    (pr-str file)))
          (is (str/includes? (:out (result "bare" "x")) "has no :AGENT: drawer"))))
      (finally
        (some-> @mgr agent/stop!)
        (emacs/stop! link)
        (fs/delete-tree dir)))))

(deftest results-after-operator-drawers
  (let [dir   (str (fs/canonicalize (fs/create-temp-dir {:prefix "sidecar-question"})))
        file  (str (fs/path dir "task.org"))
        start (str "* Task\n:PROPERTIES:\n:CUSTOM_ID: task\n:END:\n"
                   ":AGENT:\nDo it\n:END:\n")
        _     (spit file start)
        mgrs  (atom [])
        link  (emacs/start! {:target :batch :setup setup
                             :on-event (fn [e] (doseq [m @mgrs] (agent/handle-event! m e)))})
        manager! (fn [role]
                   (let [m (agent/start-polling!
                            (agent/manager link (fn [_]) {:root (str (fs/path dir role))}))]
                     (swap! mgrs conj m)
                     m))]
    (try
      (let [attach!  (fn [m name opts]
                       (let [att (agent/attach! m file (merge {:box? false :name name} opts))]
                         {:feed (:feed att) :outbox (:outbox att)}))
            doc      (attach! (manager! "doc") "writer" {:role "doc"})
            code     (attach! (manager! "code") "coder" {:role "code" :result-only true})
            text     #(:text (emacs/call link 'sidecar-text file))
            ask      (fn [q] (is (= 0 (:exit (box! doc (str ":OPERATOR:\n" q "\n:END:\n")
                                                   "append")))))
            result   (fn [body] (is (= 0 (:exit (box! code body "result" "--id" "task")))))
            in-buffer (fn [code]
                        (emacs/eval! link (format "(with-current-buffer (find-buffer-visiting %s) (goto-char (point-min)) %s)"
                                                  (pr-str file) code)))
            after    (fn [s more] (str/includes? (text) (str s "\n:END:\n" more "\n")))]
        (testing "an agent's question that is open is skipped"
          (ask "Which one?")
          (result "First.")
          (is (after "Do it" "First.")))
        (testing "one the operator answered counts"
          (in-buffer "(search-forward \"Which one?\") (insert \"\\nThe red one\")")
          (result "Second.")
          (is (after "The red one" "Second."))
          (is (after "Do it" "First.")))
        (testing "the next result replaces the one after it"
          (result "Second again.")
          (is (after "The red one" "Second again."))
          (is (not (str/includes? (text) "Second."))))
        (testing "one the operator accepted counts"
          (ask "Sure?")
          (in-buffer "(search-forward \"Sure?\") (sidecar-accept (- (point) 2) (point))")
          (result "Third.")
          (is (after "Sure?" "Third.")))
        (testing "an open question stays one across a revert"
          (ask "And now?")
          (in-buffer "(save-buffer) (revert-buffer t t)")
          (result "Fourth.")
          (is (after "Sure?" "Fourth."))
          (is (not (after "And now?" "Fourth."))))
        (testing "one the operator wrote counts"
          (in-buffer "(goto-char (point-max)) (insert \"\\n:operator:\\nGo on\\n:END:\\n\")")
          (result "Fifth.")
          (is (after "Go on" "Fifth.")))
        (testing "a question in a result counts once answered"
          (result "Which size?\n:OPERATOR:\nSize?\n:END:")
          (result "Which size?\n:OPERATOR:\nSize?\n:END:")
          (is (= 1 (count (re-seq #"Size\?\n" (text)))))
          (in-buffer "(search-forward \"\\nSize?\\n\") (insert \"Large\\n\")")
          (result "Sixth.")
          (is (after "Large" "Sixth."))))
      (finally
        (run! agent/stop! @mgrs)
        (emacs/stop! link)
        (fs/delete-tree dir)))))
