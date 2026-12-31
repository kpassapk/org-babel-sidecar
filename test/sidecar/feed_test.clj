(ns sidecar.feed-test
  "The feed's files, and the agent's commands over them, without Emacs."
  (:require [babashka.fs :as fs]
            [cheshire.core :as json]
            [clojure.string :as str]
            [clojure.test :refer [deftest is testing]]
            [sidecar.box :as box]
            [sidecar.feed :as feed]))

(defn- with-dirs [f]
  (let [root (str (fs/create-temp-dir {:prefix "sidecar-feed"}))]
    (try (f {:feed (str (fs/path root "feed")) :outbox (str (fs/path root "outbox"))})
         (finally (fs/delete-tree root)))))

(defn- box! [dirs & args]
  (let [out (java.io.StringWriter.)
        exit (binding [*out* out *err* out *in* (java.io.StringReader. "")]
               (box/run (concat ["--feed" (:feed dirs) "--outbox" (:outbox dirs)] args)))]
    {:exit exit :lines (str/split-lines (str/trim (str out)))}))

(def run-end {:event "run" :phase "end" :status "done" :file "wb.org" :line 43
              :id "3fa9c2d81b07" :name "host-os" :outline ["Host facts" "OS"]})

(deftest lines
  (is (= "5 run done wb.org:43 3fa9c2d81b07 #host-os [Host facts / OS]"
         (box/line (assoc run-end :seq 5))))
  (is (= "6 change operator+run [Host facts / Disk] [Notes]"
         (box/line {:seq 6 :event "change" :causes ["operator" "run"]
                    :headings [["Host facts" "Disk"] ["Notes"]]})))
  (is (= "7 gate declined wb.org:60" (box/line {:seq 7 :event "gate" :decision "declined" :file "wb.org" :line 60})))
  (is (= "7 gate declined wb.org:60" (box/line {:seq 7 :event "gate" :decision "declined" :file "wb.org" :line 60
                                                :agents ["agent" "agent:code"]})))
  (is (= "7 gate declined wb.org:60 agent:code"
         (box/line {:seq 7 :event "gate" :decision "declined" :file "wb.org" :line 60 :agents ["agent:code"]}))
      "a decision about another agent's block says whose")
  (is (= "9 change agent:code+run [Review]"
         (box/line {:seq 9 :event "change" :causes ["agent:code" "run"] :headings [["Review"]]})))
  (is (= "8 save wb.org" (box/line {:seq 8 :event "save" :file "wb.org"}))))

(deftest what-wakes-the-agent
  (is (feed/needs-action? run-end))
  (is (not (feed/needs-action? (assoc run-end :phase "start"))))
  (is (not (feed/needs-action? {:event "change" :causes ["operator"]})) "typing asks nothing of the agent")
  (is (not (feed/needs-action? {:event "change" :causes ["run" "operator"]})))
  (is (feed/needs-action? {:event "change" :causes ["operator" "agent:code"]}))
  (is (not (feed/needs-action? {:event "change" :causes ["agent"]})))
  (is (not (feed/needs-action? {:event "change" :causes ["run"]})))
  (is (feed/needs-action? {:event "change" :causes ["agent:code"]})
      "what another agent on the notebook changed is news")
  (is (not (feed/needs-action? {:event "change" :causes ["agent" "run"]})))
  (is (feed/needs-action? {:event "gate" :decision "declined"}))
  (is (feed/needs-action? {:event "gate" :decision "declined" :agents ["agent:code" "agent"]}))
  (is (not (feed/needs-action? {:event "gate" :decision "declined" :agents ["agent:code"]}))
      "another agent's block that was not run is that agent's business")
  (is (not (feed/needs-action? {:event "gate" :decision "approved"})))
  (is (not (feed/needs-action? {:event "edit" :ok true})))
  (is (not (feed/needs-action? {:event "save"})))
  (is (feed/needs-action? {:event "revert"})))

(deftest typing-prints-nothing
  (with-dirs
    (fn [dirs]
      (let [f    (feed/open! (:feed dirs) {:name "wb" :role "doc" :notebook "wb.org"})
            wake #(:lines (box! dirs "follow" "--wake" "--once"))]
        (feed/append! f {:event "change" :causes ["operator"] :headings [["Notes"]]})
        (feed/append! f {:event "save" :file "wb.org"})
        (is (= [""] (wake)) "not even a seq to ack: any line wakes the agent")
        (is (= ["1 change operator [Notes]" "2 save wb.org"] (:lines (box! dirs "follow" "--once"))))
        (feed/append! f run-end)
        (feed/append! f {:event "change" :causes ["operator"] :headings [["Notes"]]})
        (is (= ["3 run done wb.org:43 3fa9c2d81b07 #host-os [Host facts / OS]" "! ack 4"] (wake)))
        (box! dirs "ack" "4")
        (is (= [""] (wake)))))))

(deftest behind-counts-what-needs-action
  (with-dirs
    (fn [dirs]
      (let [f      (feed/open! (:feed dirs) {:name "wb" :role "doc" :notebook "wb.org"})
            typing {:event "change" :causes ["operator"] :headings [["Notes"]]}
            ;; the console's count and the agent's
            behind (fn [] [(feed/behind f (feed/read-cursor (:outbox dirs)))
                           (:behind (json/parse-string (first (:lines (box! dirs "status"))) true))])]
        (is (= [0 0] (behind)))
        (feed/append! f typing)
        (feed/append! f {:event "save" :file "wb.org"})
        (is (= [0 0] (behind)) "typing and saves, with nothing acked yet")
        (feed/append! f run-end)
        (feed/append! f typing)
        (feed/append! f {:event "revert" :file "wb.org"})
        (is (= [2 2] (behind)))
        (box! dirs "ack" "3")
        (is (= [1 1] (behind)))
        (box! dirs "ack" "5")
        (feed/append! f typing)
        (is (= [0 0] (behind)))
        (testing "a cursor of the feed before has acked nothing in this one"
          (let [f2 (feed/open! (:feed dirs) {:name "wb" :notebook "wb.org"})]
            (is (not= (:epoch @f) (:epoch @f2)))
            (feed/append! f2 run-end)
            (is (= 1 (feed/behind f2 (feed/read-cursor (:outbox dirs)))
                   (second (behind))))))))))

(deftest follow-and-ack
  (with-dirs
    (fn [dirs]
      (testing "no feed yet"
        (is (= ["! no feed yet at " (:feed dirs)]
               (take 2 (str/split (first (:lines (box! dirs "follow" "--once"))) #"(?<=at )")))))
      (let [f (feed/open! (:feed dirs) {:name "wb" :role "doc" :notebook "wb.org"})]
        (testing "status says whose feed it is"
          (is (= {:feed "wb" :role "doc" :notebook "wb.org" :attached true}
                 (select-keys (feed/read-json (fs/path (:feed dirs) "status.json"))
                              [:feed :role :notebook :attached])))
          (is (str/includes? (first (:lines (box! dirs "status"))) "\"role\":\"doc\"")))
        (feed/append! f (assoc run-end :phase "start" :status "running"))
        (feed/append! f run-end)
        (feed/append! f {:event "change" :causes ["run"] :headings [["Host facts" "OS"]]})
        (testing "raw gives every event; wake only what needs action, and a seq to ack"
          (is (= 3 (count (:lines (box! dirs "follow" "--once")))))
          (is (= ["2 run done wb.org:43 3fa9c2d81b07 #host-os [Host facts / OS]" "! ack 3"]
                 (:lines (box! dirs "follow" "--wake" "--once")))))
        (testing "ack moves the cursor, never back, and not past the feed"
          (is (= ["acked 2"] (:lines (box! dirs "ack" "2"))))
          (is (= ["acked 2"] (:lines (box! dirs "ack" "1"))))
          (is (= 1 (:exit (box! dirs "ack" "9"))))
          (is (= ["3 change run [Host facts / OS]"] (:lines (box! dirs "follow" "--once"))))
          (is (= 0 (feed/behind f (feed/read-cursor (:outbox dirs)))) "what is left needs nothing"))
        (testing "a run's output"
          (feed/put-output! f "3fa9c2d81b07" {:status "done" :output "Darwin 25\n" :ms 12})
          (is (= ["status: done  12 ms" "--- output" "Darwin 25"] (:lines (box! dirs "output" "3fa9c2d81b07"))))
          (is (= 1 (:exit (box! dirs "output" "../status")))))
        (testing "a new feed: the rest of the old one first, then from 1"
          (let [f2 (feed/open! (:feed dirs) {:name "wb" :notebook "wb.org"})]
            (feed/append! f2 {:event "save" :file "wb.org"})
            (let [lines (:lines (box! dirs "follow" "--once"))]
              (is (str/starts-with? (nth lines 0) "! the rest of the feed before this one"))
              (is (= "3 change run [Host facts / OS]" (nth lines 1)))
              (is (str/starts-with? (nth lines 2) "! the feed restarted"))
              (is (= "1 save wb.org" (nth lines 3))))
            (is (= ["acked 1"] (:lines (box! dirs "ack" "1"))))
            (is (= [""] (:lines (box! dirs "follow" "--once"))))
            (feed/close! f2)
            (is (= ["! detached: the operator ended the session, or the sidecar stopped"]
                   (:lines (box! dirs "follow" "--once"))))
            (is (= 1 (:exit (box! dirs "append" "text"))))))))))

(deftest outbox-is-read-with-care
  (with-dirs
    (fn [{:keys [outbox]}]
      (let [edits (fs/path outbox "edits")]
        (fs/create-dirs edits)
        (spit (str (fs/path edits "a.json")) "{\"op\":\"append\",\"text\":\"x\"}")
        (spit (str (fs/path edits "b.json")) "[1]")
        (spit (str (fs/path edits "c.json")) (apply str (repeat (inc feed/max-edit-bytes) "x")))
        (spit (str (fs/path edits "bad name!.json")) "{}")
        (spit (str (fs/path edits ".hidden.json")) "{}")
        (fs/create-sym-link (fs/path edits "link.json") "/etc/passwd")
        (fs/create-dirs (fs/path edits "dir.json"))
        (let [got (into {} (map (juxt :id #(or (:edit %) (:error %)))) (feed/take-edits! outbox))]
          (is (= {:op "append" :text "x"} (got "a")))
          (is (= "the edit is not a JSON object" (got "b")))
          (is (= "the edit is larger than 1 MB" (got "c")))
          (is (= "the edit's name is not a plain id" (got "bad name!")))
          (is (= "the edit is not a regular file" (got "link")))
          (is (= "the edit is not a regular file" (got "dir")))
          (is (not (contains? got ".hidden"))))
        (is (fs/exists? "/etc/passwd"))
        (is (empty? (remove #(str/starts-with? (str (fs/file-name %)) ".")
                            (filter fs/regular-file? (fs/list-dir edits))))
            "what was read is gone")))))
