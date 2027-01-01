;;; sidecar.el --- Emacs side of org-babel-sidecar -*- lexical-binding: t; -*-

;; Loaded into the operator's Emacs by the sidecar, over its podless
;; connection; nothing goes in an init file.  It does three things:
;;
;;   - tells the sidecar what happens in org notebooks (org-mode buffers
;;     that visit a file): block runs and their results, edits, saves,
;;     reverts, where the operator is;
;;   - applies the edits of the agents attached to a buffer, one undo
;;     step each, and marks the text each of them wrote as its own;
;;   - asks before a block an agent wrote or changed is run (the gate).
;;
;; A buffer has one agent per role at most: a second agent attaches in
;; another role, with its own name.  An agent may be attached to write
;; results only: the text after a heading's :AGENT: drawer, or after an
;; :OPERATOR: drawer the operator answered.
;;
;; The hooks and advice that report are removed when the last sidecar
;; disconnects.  The gate stays for as long as this file is loaded: text
;; an agent wrote stays marked, and asked about, until it is accepted.
;;
;; Events go out on the podless topic "sidecar", each a map with :event
;; and :time.  See doc/protocol.md.
;;
;; Lisp in this Emacs hears of an agent's writes and of their acceptance
;; through `sidecar-text-written-functions' and
;; `sidecar-text-accepted-functions'.  To show what is not accepted, it
;; asks `sidecar-unaccepted', again on `sidecar-unaccepted-changed-hook'.

;;; Code:

(require 'org)
(require 'org-element)
(require 'ob-core)
(require 'ob-comint)
(require 'ob-eval)
(require 'cl-lib)
(require 'subr-x)

(declare-function podless-publish "podless")
(declare-function podless-conn-id "podless")
(defvar podless-connection-cleanup-functions)

(defconst sidecar-version "0.1.0"
  "The version of org-babel-sidecar this file belongs to.")

(defgroup sidecar nil
  "The Emacs side of org-babel-sidecar."
  :group 'org)

(defface sidecar-agent
  '((t :inherit warning))
  "Face of the bar beside text an agent wrote that is not accepted yet.
An agent whose role is in `sidecar-role-faces' has the face named there."
  :group 'sidecar)

(defface sidecar-agent-code
  '((t :inherit font-lock-function-name-face))
  "Face of the bar beside text the agent in the role \"code\" wrote."
  :group 'sidecar)

(defconst sidecar-default-role "doc"
  "The role of an agent that is attached without one.")

(defcustom sidecar-role-faces '(("code" . sidecar-agent-code))
  "The face of the bar beside an agent's text, by the agent's role.
A role that is not here has `sidecar-agent'."
  :type '(alist :key-type string :value-type face)
  :group 'sidecar)

(defcustom sidecar-max-output (* 256 1024)
  "The most characters of one run's output sent to the sidecar.
A longer output keeps its first and last halves."
  :type 'integer
  :group 'sidecar)

(defcustom sidecar-async-stall-seconds 5
  "How long an async session may sit at its prompt, its run not ended.
After that the run's end marker is sent to the session again: a command
of the block read the session's input and took the marker with it."
  :type 'number
  :group 'sidecar)

(defvar sidecar-confirm-function #'sidecar--confirm
  "Called with BUFFER, BEG, END and WHAT to ask whether a block may run.
WHAT says why it is asked.  Returns non-nil for yes.")

(defvar sidecar-text-written-functions nil
  "Abnormal hook run after an agent's edit is applied.
Each function is called with BEG, END and ROLE: the edit wrote BEG..END,
and ROLE is the agent's.  BEG equals END when it only deleted.  The
notebook's buffer is current and widened.  An error in a function is
shown as a message, and the edit stands.")

(defvar sidecar-text-accepted-functions nil
  "Abnormal hook run after agent text is accepted.
By `sidecar-accept' or `sidecar-accept-buffer', or by saying yes when a
block the agent wrote is about to run.  Each function is called with
BEG, END and ROLES: the agents' text in BEG..END was accepted, and ROLES
are the roles of those agents.  The buffer is current and widened.  An
error in a function is shown as a message, and the text stays accepted.")

(defvar sidecar-unaccepted-changed-hook nil
  "Normal hook run after what `sidecar-unaccepted' returns has changed.
That is, how many pieces each role has: not where they are, nor their
text.  Whatever changed it counts: an agent's edit, an acceptance, the
operator's typing, an undo, a revert.  It runs from a timer, shortly
after the change, once for changes made together.  The notebook's buffer
is current and widened.  An error in a function is shown as a message.
It does not run when the buffer is killed.")

;;;; ---------------------------------------------------------------- state

(defvar sidecar--clients nil
  "The podless connection ids of the sidecars attached to this Emacs.")

(defvar sidecar--attached (make-hash-table :test 'eq)
  "Base buffer to its attachments, a plist: :agents, :causes, :timer.
:agents is a list of plists with :name, :role and :result-only, one per role
at most.
:causes is who changed the buffer since its text was sent: `operator',
`run', and the role, a string, of each agent whose edit was applied.
Global, not buffer-local: `revert-buffer' kills buffer-locals.")

;; A buffer attached by a sidecar.el from before roles has one agent,
;; under :name.  That sidecar may still be running.
(maphash (lambda (buffer att)
           (when (and (plist-member att :name) (not (plist-member att :agents)))
             (puthash buffer
                      (list :agents (list (list :name (plist-get att :name)
                                                :role sidecar-default-role))
                            :causes (plist-get att :causes)
                            :timer (plist-get att :timer))
                      sidecar--attached)))
         sidecar--attached)

(defvar sidecar--run nil
  "The run in progress, a plist, while `org-babel-execute-src-block' runs.")

(defvar sidecar--pending-async nil
  "Async runs whose result has not arrived, as (MARKER . RUN).")

(defvar sidecar--async-timer nil
  "The timer that watches the sessions of `sidecar--pending-async'.")

(defvar sidecar--in-async-filter nil
  "Non-nil while ob-comint inserts the result of an async run.")

(defvar sidecar--cause nil
  "Who is changing the buffer now: nil, the operator; `run'; or `agent'.")

(defvar sidecar--writer nil
  "The role of the agent whose edit is being applied, or nil.")

(defvar sidecar--written nil
  "What the edit being applied wrote, as (BEG . END).")

(defvar sidecar--marks 0
  "How many marks were made: each agent overlay has its number.")

(defvar sidecar--unaccepted (make-hash-table :test 'eq :weakness 'key)
  "Base buffer with agent text to a plist: :told and :timer.
:told is the `sidecar--unaccepted-summary' when
`sidecar-unaccepted-changed-hook' last ran there, and :timer is set while
it is to be looked at again.  Global, not buffer-local: `revert-buffer'
kills buffer-locals.")

(defvar sidecar--last-error nil
  "The error of the last failed run, so it is not reported twice.")

(defvar sidecar--reverting (make-hash-table :test 'eq :weakness 'key)
  "Buffer to the agent-written texts it held before a revert.
Each is (TEXT . ROLE), the oldest mark first.")

(defvar sidecar--reverting-questions
  (make-hash-table :test 'eq :weakness 'key)
  "Buffer to the texts of its open questions, held across a revert.")

(defvar sidecar--focus nil
  "The (FILE . LINE) last told as the operator's place.")

(defvar sidecar--focus-timer nil)

;;;; ---------------------------------------------------------------- publish

(defun sidecar--file (&optional buffer)
  "The file BUFFER visits, as a truename, or nil.  An indirect buffer has
its base buffer's."
  (let* ((buffer (or buffer (current-buffer)))
         (file (buffer-file-name (or (buffer-base-buffer buffer) buffer))))
    (and file (file-truename file))))

(defun sidecar--notebook-p (&optional buffer)
  "Whether BUFFER is an org-mode buffer visiting a file."
  (with-current-buffer (or buffer (current-buffer))
    (and (derived-mode-p 'org-mode) (sidecar--file) t)))

(defun sidecar--publish (event &rest fields)
  "Send EVENT with FIELDS, a plist, to every sidecar.
A broadcast: an event made while one sidecar's request is served is
still for all of them."
  (when sidecar--clients
    (condition-case err
        (podless-publish
         "sidecar"
         (append (list :event event
                       :time (format-time-string "%FT%T.%3N%z"))
                 fields)
         t)
      (error (message "sidecar: %s not sent: %s"
                      event (error-message-string err))))))

(defun sidecar--cap (text)
  "TEXT, cut to `sidecar-max-output' by dropping its middle."
  (if (or (null text) (<= (length text) sidecar-max-output))
      text
    (let ((half (/ sidecar-max-output 2)))
      (concat (substring text 0 half)
              (format "\n… %d characters left out …\n"
                      (- (length text) (* 2 half)))
              (substring text (- half))))))

(defun sidecar--run-hook (hook &rest args)
  "Run the abnormal hook HOOK with ARGS, for Lisp that is not the sidecar's.
Each function runs widened, and what it does to point or the current
buffer is undone.  An error is demoted to a message: the functions after
it still run, and what comes after the hook is still done."
  (run-hook-wrapped
   hook
   (lambda (f)
     (save-excursion
       (save-restriction
         (widen)
         (save-match-data
           (with-demoted-errors "sidecar: hook: %S"
             (apply f args)))))
     ;; non-nil would stop the hook here
     nil)))

;;;; ---------------------------------------------------------------- blocks

(defconst sidecar--runnable
  '(src-block inline-src-block babel-call inline-babel-call)
  "The element types `org-babel-execute-src-block' runs.")

(defun sidecar--block-region (pos)
  "The runnable element at POS as (TYPE BEG END ELEMENT), or nil.
BEG is before its #+name and #+header lines; END is after its last line,
before the blank lines and #+RESULTS that follow."
  (save-excursion
    (goto-char pos)
    (let* ((el (org-element-context))
           (type (org-element-type el)))
      (when (memq type sidecar--runnable)
        (list type
              (org-element-property :begin el)
              (save-excursion
                (goto-char (org-element-property :end el))
                (skip-chars-backward " \t\n")
                (point))
              el)))))

(defun sidecar--outline (pos)
  "The headings over POS, outermost first, as a vector; nil before the first."
  (let ((path (ignore-errors
                (save-excursion
                  (goto-char pos)
                  (org-get-outline-path t)))))
    (and path (vconcat (mapcar #'substring-no-properties path)))))

(defun sidecar--plain-result (text)
  "TEXT, what stands under #+RESULTS, without Org's wrapping.
The `: ' before each line of a short result and the #+begin_example
lines around a long one are Org's, not the block's output."
  (let ((lines (split-string text "\n")))
    (cond
     ((cl-every (lambda (l) (string-match-p "\\`[ \t]*\\(:\\( \\|\\'\\)\\|\\'\\)" l)) lines)
      (mapconcat (lambda (l) (replace-regexp-in-string "\\`[ \t]*: ?" "" l))
                 lines "\n"))
     ((string-match "\\`[ \t]*#\\+begin_example[^\n]*\n\\(\\(?:.\\|\n\\)*?\\)\n?[ \t]*#\\+end_example[ \t\n]*\\'"
                    text)
      (match-string 1 text))
     (t text))))

(defun sidecar--results-text (pos)
  "The output under #+RESULTS of the block at POS, or nil."
  (ignore-errors
    (save-excursion
      (goto-char pos)
      (when-let* ((where (org-babel-where-is-src-block-result)))
        (goto-char where)
        (forward-line 1)
        (sidecar--plain-result
         (buffer-substring-no-properties (point) (org-babel-result-end)))))))

(defun sidecar--new-id ()
  "A run id: 12 hex digits."
  (substring (md5 (format "%s%s%s" (float-time) (random) (emacs-pid))) 0 12))

;;;; ---------------------------------------------------------------- agent text
;;
;; Text an agent wrote carries an overlay with `sidecar-agent', and the
;; agent's role in `sidecar-role': each agent's text is marked as its
;; own.  A block an agent touched is marked whole, so that deleting one
;; word from a block (`--dry-run', say) is seen as much as writing one.

(defun sidecar--agent-overlays (beg end)
  "The agent overlays that overlap BEG..END."
  (seq-filter (lambda (o) (overlay-get o 'sidecar-agent))
              (overlays-in beg end)))

(defun sidecar--role (overlay)
  "The role of the agent that made OVERLAY, an agent overlay."
  (or (overlay-get overlay 'sidecar-role) sidecar-default-role))

(defun sidecar--by-age (overlays)
  "OVERLAYS, agent overlays, the oldest mark first."
  (sort (copy-sequence overlays)
        (lambda (a b) (< (or (overlay-get a 'sidecar-mark) 0)
                         (or (overlay-get b 'sidecar-mark) 0)))))

(defun sidecar--roles (overlays)
  "The roles of the agents that made OVERLAYS, each role once."
  (delete-dups (mapcar #'sidecar--role (sidecar--by-age overlays))))

(defun sidecar--any-agent-text-p ()
  "Whether the current buffer holds agent text that is not accepted."
  (save-restriction
    (widen)
    (and (sidecar--agent-overlays (point-min) (point-max)) t)))

(defun sidecar--text-roles ()
  "The roles of the agents whose text here is not accepted."
  (save-restriction
    (widen)
    (sidecar--roles (sidecar--agent-overlays (point-min) (point-max)))))

(defun sidecar-unaccepted (&optional buffer)
  "The agents' text in BUFFER, default the current, that is not accepted.
A list of pieces in the order of the buffer, each a plist with :beg, :end
and :role, the role of the agent whose text it is.  Text of one role that
is contiguous is one piece.  Where two agents wrote, their pieces overlap.
An indirect buffer has its base buffer's.  See
`sidecar-unaccepted-changed-hook' for when to ask again."
  (with-current-buffer (or (buffer-base-buffer buffer) buffer (current-buffer))
    (save-restriction
      (widen)
      (let (pieces)
        (dolist (o (sort (sidecar--agent-overlays (point-min) (point-max))
                         (lambda (a b) (< (overlay-start a) (overlay-start b)))))
          (let* ((role (sidecar--role o))
                 (last (cl-find role pieces :test #'equal
                                :key (lambda (p) (plist-get p :role)))))
            (if (and last (<= (overlay-start o) (plist-get last :end)))
                (plist-put last :end (max (overlay-end o) (plist-get last :end)))
              (push (list :beg (overlay-start o) :end (overlay-end o) :role role)
                    pieces))))
        (nreverse pieces)))))

;; What is not accepted changes with an agent's edit and an acceptance, but
;; also when the operator deletes the text, undoes or reverts.  The marks'
;; own `modification-hooks' do not tell of a mark whose text is all
;; deleted: it is gone before the call after the change.  So every change
;; to a buffer with marks has it looked at again, shortly, and the hook runs
;; when it is not as last told.  This goes on after a detach, for as long
;; as there are marks.

(defun sidecar--unaccepted-summary ()
  "What `sidecar-unaccepted-changed-hook' tells of: each piece's role, sorted."
  (sort (mapcar (lambda (p) (plist-get p :role)) (sidecar-unaccepted))
        #'string<))

(defun sidecar--unaccepted-soon (&rest _)
  "Look shortly at what is not accepted here, if the buffer had agent text.
On `after-change-functions' while any buffer has."
  (let* ((buffer (or (buffer-base-buffer) (current-buffer)))
         (entry (gethash buffer sidecar--unaccepted)))
    (when (and entry (not (plist-get entry :timer)))
      (puthash buffer
               (plist-put entry :timer
                          (run-with-timer 0.3 nil #'sidecar--unaccepted-check
                                          buffer))
               sidecar--unaccepted))))

(defun sidecar--unaccepted-watch ()
  "Watch the current buffer, which has agent text, until it has none."
  (let ((buffer (or (buffer-base-buffer) (current-buffer))))
    (unless (gethash buffer sidecar--unaccepted)
      (puthash buffer (list :told nil :timer nil) sidecar--unaccepted))
    (add-hook 'after-change-functions #'sidecar--unaccepted-soon)
    (sidecar--unaccepted-soon)))

(defun sidecar--unaccepted-check (buffer)
  "Run `sidecar-unaccepted-changed-hook' in BUFFER if it has news.
Stop watching BUFFER when it has no agent text left."
  (let ((told (plist-get (gethash buffer sidecar--unaccepted) :told))
        (now (and (buffer-live-p buffer)
                  (with-current-buffer buffer (sidecar--unaccepted-summary)))))
    (if now
        (puthash buffer (list :told now :timer nil) sidecar--unaccepted)
      (remhash buffer sidecar--unaccepted)
      (when (zerop (hash-table-count sidecar--unaccepted))
        (remove-hook 'after-change-functions #'sidecar--unaccepted-soon)))
    (when (and (buffer-live-p buffer) (not (equal now told)))
      (with-current-buffer buffer
        (sidecar--run-hook 'sidecar-unaccepted-changed-hook)))))

;; The bar beside agent text is drawn a line at a time, by an overlay on
;; the line's first character.  `line-prefix' on the agent overlay would
;; draw it too, but hides the `line-prefix' of `org-indent-mode', a text
;; property, and with it the indentation.  On a graphic frame the bar is
;; in the fringe; a terminal has none, and shows it before the text.
;; Its face is of the agent's role; where two agents wrote on a line, of
;; the one that wrote last.

(when (fboundp 'define-fringe-bitmap)
  (define-fringe-bitmap 'sidecar-bar [#b11100000] nil nil '(center t)))

(defun sidecar--role-face (role)
  "The face of the bar beside the text of the agent in ROLE."
  (or (cdr (assoc role sidecar-role-faces)) 'sidecar-agent))

(defun sidecar--bar (face)
  "The bar of a line an agent wrote, in FACE."
  (propertize "▎" 'face face
              'display `(when (display-graphic-p)
                          left-fringe sidecar-bar ,face)))

(defun sidecar--bars (beg end)
  "Draw again the bars of the lines of BEG..END."
  (save-excursion
    (save-restriction
      (widen)
      (let ((b (progn (goto-char (min beg (point-max)))
                      (line-beginning-position)))
            (e (progn (goto-char (min end (point-max)))
                      (min (1+ (line-end-position)) (point-max)))))
        (dolist (o (overlays-in b e))
          (when (overlay-get o 'sidecar-bar)
            (delete-overlay o)))
        (goto-char b)
        (while (< (point) e)
          (when-let* ((marks (sidecar--agent-overlays
                              (point)
                              (min (1+ (line-end-position)) (point-max)))))
            ;; on the first character, and moving with it
            (let ((o (make-overlay (point) (1+ (point)) nil t nil))
                  (newest (car (last (sidecar--by-age marks)))))
              (overlay-put o 'sidecar-bar t)
              (overlay-put o 'evaporate t)
              (overlay-put o 'before-string
                           (sidecar--bar
                            (sidecar--role-face (sidecar--role newest))))))
          (forward-line 1))))))

(defun sidecar--on-agent-change (overlay after beg end &optional _len)
  "A modification hook of the agent overlays: the lines may have changed.
A result that is changed is not replaced by the next one."
  (when after
    (overlay-put overlay 'sidecar-result nil)
    (sidecar--bars beg end)))

(defun sidecar--overlay (beg end &optional role mark)
  "Mark BEG..END as written by the agent in ROLE, default the one writing.
MARK is the number of a mark that is made again; a new mark is the newest."
  (when (< beg end)
    (let ((o (make-overlay beg end nil t nil))
          (role (or role sidecar--writer sidecar-default-role)))
      (overlay-put o 'sidecar-agent t)
      (overlay-put o 'sidecar-role role)
      (overlay-put o 'sidecar-mark (or mark (cl-incf sidecar--marks)))
      (overlay-put o 'evaporate t)
      (overlay-put o 'modification-hooks '(sidecar--on-agent-change))
      (overlay-put o 'help-echo
                   (format "Written by the %s agent; M-x sidecar-accept" role))
      (sidecar--bars beg end)
      (sidecar--unaccepted-watch)
      o)))

;; An :OPERATOR: drawer an agent wrote is a question to the operator.  It
;; carries a second overlay, `sidecar-question', until the operator changes
;; or accepts it: a result does not go after a question still open.  The
;; agent overlay cannot tell, since what is typed inside it is part of it.

(defun sidecar--on-question-change (overlay after &rest _)
  "Drop OVERLAY, a question's, once someone but an agent changed it."
  (when (and after (not (eq sidecar--cause 'agent)))
    (delete-overlay overlay)))

(defun sidecar--question-overlays (beg end)
  "The question overlays that overlap BEG..END."
  (seq-filter (lambda (o) (overlay-get o 'sidecar-question))
              (overlays-in beg end)))

(defun sidecar--question (beg end)
  "Mark BEG..END, an :OPERATOR: drawer, as a question not answered yet."
  (let ((o (make-overlay beg end nil t nil)))
    (overlay-put o 'sidecar-question t)
    (overlay-put o 'evaporate t)
    (overlay-put o 'modification-hooks '(sidecar--on-question-change))))

(defun sidecar--drawer-after ()
  "The start of the line after the :END: of the drawer at point."
  (save-excursion
    (goto-char (org-element-property :end (org-element-at-point)))
    (skip-chars-backward " \t\n")
    (forward-line 1)
    (point)))

(defun sidecar--mark-questions (beg end)
  "Mark the :OPERATOR: drawers that an agent's edit of BEG..END opened.
Those are the drawers whose first line it wrote, or wrote part of: an
edit inside a drawer of the operator's does not make it a question."
  (let ((case-fold-search t))
    (save-excursion
      (goto-char beg)
      (beginning-of-line)
      (while (re-search-forward "^[ \t]*:OPERATOR:[ \t]*$" nil t)
        (let ((first (match-beginning 0))
              (last (match-end 0)))
          (when (and (< first end) (> last beg))
            (save-excursion
              (goto-char first)
              (when (and (eq (org-element-type (org-element-at-point)) 'drawer)
                         (not (sidecar--question-overlays first last)))
                (sidecar--question first (1- (sidecar--drawer-after)))))))))))

(defun sidecar--blocks-touching (beg end)
  "The regions (BEG . END) of the runnable elements that overlap BEG..END."
  (let ((case-fold-search t)
        (points (list beg end))
        regions)
    (save-excursion
      (goto-char beg)
      (while (re-search-forward "^[ \t]*#\\+\\(begin_src\\|call:\\)" end t)
        (push (match-beginning 0) points)))
    (dolist (pos points)
      (pcase (ignore-errors (sidecar--block-region pos))
        (`(,_ ,b ,e ,_)
         (when (and (<= b end) (>= e beg))
           (cl-pushnew (cons b e) regions :test #'equal)))))
    regions))

(defun sidecar--mark (beg end)
  "Mark what an edit of BEG..END wrote: the text, and each block it touched.
The marks are of the agent that is writing."
  (sidecar--overlay beg end)
  (sidecar--mark-questions beg end)
  (let ((role (or sidecar--writer sidecar-default-role)))
    (pcase-dolist (`(,b . ,e) (sidecar--blocks-touching beg end))
      (let ((own (cl-find-if (lambda (o) (and (<= (overlay-start o) b)
                                              (>= (overlay-end o) e)
                                              (equal (sidecar--role o) role)))
                             (sidecar--agent-overlays b e))))
        (if (not own)
            (sidecar--overlay b e)
          ;; this agent's mark is over the block already, and is the
          ;; newest there again
          (overlay-put own 'sidecar-mark (cl-incf sidecar--marks))
          (sidecar--bars b e)))))
  (force-mode-line-update))

(defun sidecar--clear (beg end)
  "Accept BEG..END: no agent overlay covers it afterwards.
An overlay that reaches past it keeps what is outside.
Runs `sidecar-text-accepted-functions' when there was agent text."
  (mapc #'delete-overlay (sidecar--question-overlays beg end))
  (let* ((overlays (sidecar--agent-overlays beg end))
         (roles (sidecar--roles overlays)))
    (dolist (o overlays)
      ;; a result accepted in part is kept whole: see `sidecar--result'
      (overlay-put o 'sidecar-result nil)
      (let ((ob (overlay-start o))
            (oe (overlay-end o)))
        (cond ((and (>= ob beg) (<= oe end)) (delete-overlay o))
              ((< ob beg)
               (move-overlay o ob beg)
               (when (> oe end)
                 (sidecar--overlay end oe (sidecar--role o)
                                   (overlay-get o 'sidecar-mark))))
              (t (move-overlay o end oe)))))
    (sidecar--bars beg end)
    (sidecar--unaccepted-soon)
    (force-mode-line-update)
    (when roles
      (sidecar--run-hook 'sidecar-text-accepted-functions beg end roles))))

(defun sidecar-accept (beg end)
  "Accept the agents' text in the region, or the block or text at point.
Accepted text is no longer asked about before it runs."
  (interactive
   (cond ((use-region-p) (list (region-beginning) (region-end)))
         ((sidecar--block-region (point))
          (pcase-let ((`(,_ ,b ,e ,_) (sidecar--block-region (point))))
            (list b e)))
         (t (let ((os (sidecar--agent-overlays (point) (1+ (point)))))
              (if os
                  (list (apply #'min (mapcar #'overlay-start os))
                        (apply #'max (mapcar #'overlay-end os)))
                (user-error "No agent text here"))))))
  (let ((roles (sidecar--roles (sidecar--agent-overlays beg end))))
    (sidecar--clear beg end)
    (when (sidecar--notebook-p)
      (sidecar--publish "gate" :decision "accepted" :file (sidecar--file)
                        :line (line-number-at-pos beg t)
                        :agents (vconcat roles)))))

(defun sidecar-accept-buffer ()
  "Accept all of the agents' text in this buffer."
  (interactive)
  (save-restriction
    (widen)
    (sidecar-accept (point-min) (point-max))))

(defun sidecar-next-agent-text ()
  "Move to the next text an agent wrote that is not accepted."
  (interactive)
  (let ((pos (next-single-char-property-change (point) 'sidecar-agent)))
    (unless (get-char-property pos 'sidecar-agent)
      (setq pos (next-single-char-property-change pos 'sidecar-agent)))
    (if (< pos (point-max))
        (goto-char pos)
      (user-error "No more agent text"))))

;; A revert replaces the buffer's text, and overlays with it.  The texts
;; are kept across it, each with its agent's role, and marked again where
;; they still stand.

(defun sidecar--before-revert ()
  (when (sidecar--any-agent-text-p)
    (save-restriction
      (widen)
      (puthash (current-buffer)
               (delete-dups
                (mapcar (lambda (o)
                          (cons (buffer-substring-no-properties
                                 (overlay-start o) (overlay-end o))
                                (sidecar--role o)))
                        (sidecar--by-age
                         (sidecar--agent-overlays (point-min) (point-max)))))
               sidecar--reverting)
      (puthash (current-buffer)
               (mapcar (lambda (o)
                         (buffer-substring-no-properties
                          (overlay-start o) (overlay-end o)))
                       (sidecar--question-overlays (point-min) (point-max)))
               sidecar--reverting-questions))))

(defun sidecar--after-revert ()
  (when-let* ((marks (gethash (current-buffer) sidecar--reverting)))
    (remhash (current-buffer) sidecar--reverting)
    (save-excursion
      (save-restriction
        (widen)
        (remove-overlays (point-min) (point-max) 'sidecar-agent t)
        (remove-overlays (point-min) (point-max) 'sidecar-bar t)
        (remove-overlays (point-min) (point-max) 'sidecar-question t)
        (pcase-dolist (`(,text . ,role) marks)
          (goto-char (point-min))
          (when (search-forward text nil t)
            (sidecar--overlay (match-beginning 0) (match-end 0) role)))
        (dolist (text (gethash (current-buffer) sidecar--reverting-questions))
          (goto-char (point-min))
          (when (search-forward text nil t)
            (sidecar--question (match-beginning 0) (match-end 0))))
        (remhash (current-buffer) sidecar--reverting-questions))))
  (sidecar--unaccepted-soon)
  (sidecar--on-revert))

(add-hook 'before-revert-hook #'sidecar--before-revert)
(add-hook 'after-revert-hook #'sidecar--after-revert)

;;;; ---------------------------------------------------------------- refusals
;;
;; Org evaluates Emacs Lisp it finds in header arguments, and in table
;; formulas, before any question is asked.  Emacs evaluates file-local
;; variables on the next visit.  An agent's edit may not write either.

(defconst sidecar--header-line
  "^[ \t]*\\(?:#\\+\\(?:begin_src\\|headers?:\\|property:\\|call:\\|tblfm:\\)\\|:header-args[^ \t\n]*:\\)"
  "A line whose arguments Org may evaluate.")

(defconst sidecar--inline-elisp
  (concat "src_[^ \t\n[{]+\\[[^]\n]*[ \t=][(`']"
          "\\|call_[^ \t\n[(]+\\(?:\\[[^]\n]*\\]\\)?([^)\n]*=[ \t]*[(`']"
          "\\|call_[^ \t\n[(]+[^ \t\n]*\\[[^]\n]*[ \t=][(`']")
  "An inline block or call with Emacs Lisp in its arguments.")

(defun sidecar--elisp-refusal (text)
  "Why TEXT, whole lines, would have Org evaluate Emacs Lisp; nil if not."
  (let ((case-fold-search t)
        why)
    (dolist (line (split-string text "\n"))
      (cond
       (why)
       ((and (string-match-p sidecar--header-line line)
             (string-match-p "[ \t=,[(][(`']" line))
        (setq why (format "Emacs Lisp in the arguments of `%s': Org \
evaluates it before asking" (string-trim line))))
       ((string-match-p sidecar--inline-elisp line)
        (setq why (format "Emacs Lisp in the arguments of an inline block \
or call in `%s'" (string-trim line))))))
    why))

(defun sidecar--refusal (text)
  "Why TEXT, whole lines, may not be written by an agent; nil if it may."
  (let ((case-fold-search t))
    (cond
     ((string-match-p "Local Variables:" text)
      "a `Local Variables:' line: Emacs would evaluate it")
     ((string-match-p "^[ \t]*#\\+setupfile:" text)
      "#+SETUPFILE: Org would load it")
     (t (sidecar--elisp-refusal text)))))

(defun sidecar--first-lines-refusal (pos text)
  "Why TEXT may not be written at POS, because of the file's first lines."
  (and (string-search "-*-" text)
       (<= (line-number-at-pos pos t) 2)
       "`-*-' on the file's first lines: Emacs would read variables from it"))

;;;; ---------------------------------------------------------------- the gate

(defun sidecar--confirm (buffer beg end what)
  "Show BUFFER's BEG..END and ask whether to run it.  WHAT says why."
  (let ((text (with-current-buffer buffer (buffer-substring beg end)))
        (review (get-buffer-create "*sidecar review*")))
    (with-current-buffer review
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert (propertize what 'face 'warning) "\n\n" text "\n")
        (goto-char (point-min))
        (setq buffer-read-only t)))
    (save-window-excursion
      (display-buffer review '(display-buffer-at-bottom
                               (window-height . fit-window-to-buffer)))
      (y-or-n-p "Run this block? "))))

(defun sidecar--agents-phrase (roles)
  "The agents in ROLES, as the gate names them: \"doc and code agents\"."
  (if (cdr roles)
      (format "%s and %s agents"
              (string-join (butlast roles) ", ") (car (last roles)))
    (format "%s agent" (car roles))))

(defun sidecar--gate (pos)
  "Ask before the block at POS runs, if an agent wrote or changed it.
Signals a `user-error' when the operator says no, or when the block may
not run at all.  Does nothing in a buffer without agent text."
  (when (and pos (sidecar--any-agent-text-p))
    (pcase (sidecar--block-region pos)
      (`(,type ,beg ,end ,el)
       (let* ((regions (list (cons beg end)))
              (callee (and (memq type '(babel-call inline-babel-call))
                           (org-element-property :call el)))
              (callee-pos (and callee (org-babel-find-named-block callee)))
              (_ (when callee-pos
                   (pcase (sidecar--block-region callee-pos)
                     (`(,_ ,b ,e ,_) (push (cons b e) regions)))))
              (touched (mapcan (lambda (r)
                                 (sidecar--agent-overlays (car r) (cdr r)))
                               regions))
              (noweb (and (not touched)
                          (string-match-p
                           "<<[^ \t\n][^\n]*>>"
                           (or (org-element-property :value el) ""))))
              (line (line-number-at-pos beg t))
              (file (sidecar--file))
              ;; whose text the question is about
              (roles (cond (touched (sidecar--roles touched))
                           (noweb (sidecar--text-roles))))
              (agents (vconcat roles)))
         (when (or touched noweb)
           (when-let* ((refusal (sidecar--elisp-refusal
                                 (mapconcat (lambda (r)
                                              (buffer-substring-no-properties
                                               (car r) (cdr r)))
                                            regions "\n"))))
             (sidecar--publish "gate" :decision "refused" :file file
                               :line line :reason refusal :agents agents)
             (user-error "sidecar: not run: %s" refusal))
           (if (funcall sidecar-confirm-function (current-buffer) beg end
                        (if touched
                            (format "The %s wrote or changed this block, and \
you have not run it since."
                                    (sidecar--agents-phrase roles))
                          "This block has noweb references, and the buffer \
holds agent text you have not accepted."))
               (progn
                 (when touched
                   (pcase-dolist (`(,b . ,e) regions) (sidecar--clear b e)))
                 (sidecar--publish "gate" :decision "approved" :file file
                                   :line line :agents agents))
             (sidecar--publish "gate" :decision "declined" :file file
                               :line line :agents agents)
             (user-error "sidecar: not run"))))))))

;;;; ---------------------------------------------------------------- runs

(defun sidecar--run-fields (run)
  "The fields every event of RUN carries."
  (list :id (plist-get run :id)
        :file (plist-get run :file)
        :buffer (plist-get run :buffer)
        :line (plist-get run :line)
        :name (plist-get run :name)
        :lang (plist-get run :lang)
        :outline (plist-get run :outline)
        :parent (plist-get run :parent)))

(defun sidecar--run-end (run status &rest fields)
  "Tell that RUN ended with STATUS, and FIELDS."
  (apply #'sidecar--publish "run"
         (append (list :phase "end" :status status
                       :ms (round (* 1000 (- (float-time)
                                             (plist-get run :start)))))
                 (sidecar--run-fields run)
                 fields)))

(defun sidecar--start-run (pos info)
  "Tell that the block at POS, with org-babel INFO or nil, starts; return the run."
  (let* ((region (ignore-errors (sidecar--block-region pos)))
         (el (nth 3 region))
         (run (list :id (sidecar--new-id)
                    :start (float-time)
                    :pos pos
                    :file (sidecar--file)
                    :buffer (buffer-name)
                    :line (line-number-at-pos pos t)
                    :name (or (nth 4 info)
                              (and el (org-element-property :name el)))
                    :lang (or (nth 0 info)
                              (and el (org-element-property :language el)))
                    :outline (sidecar--outline pos)
                    :parent (plist-get sidecar--run :id))))
    (apply #'sidecar--publish "run"
           (append (list :phase "start" :status "running"
                         :body (sidecar--cap
                                (or (nth 1 info)
                                    (and el (org-element-property :value el))
                                    (and el (org-element-property :call el)))))
                   (sidecar--run-fields run)))
    run))

(defun sidecar--around-execute (orig &rest args)
  "Around `org-babel-execute-src-block': the gate, then the run's events."
  (let* ((info (nth 1 args))
         (pos (or (nth 5 info)
                  (ignore-errors (org-babel-where-is-src-block-head))
                  org-babel-current-src-block-location)))
    (sidecar--gate pos)
    (if (not (and sidecar--clients pos (sidecar--notebook-p)))
        (apply orig args)
      (let* ((sidecar--run (sidecar--start-run pos info))
             (value
              (condition-case err
                  (apply orig args)
                (quit
                 (sidecar--run-end sidecar--run "cancelled")
                 (signal (car err) (cdr err)))
                (error
                 (setq sidecar--last-error err)
                 (sidecar--run-end sidecar--run "error"
                                   :error (error-message-string err)
                                   :exit (plist-get sidecar--run :exit)
                                   :stderr (sidecar--cap
                                            (plist-get sidecar--run :stderr)))
                 (signal (car err) (cdr err)))))
             (run sidecar--run))
        (if (plist-get run :async)
            (progn
              ;; ob-comint's placeholder, the id its markers carry
              (setq run (plist-put run :uuid (and (stringp value) value)))
              (push (cons (copy-marker pos) run) sidecar--pending-async)
              (sidecar--async-watch)
              (apply #'sidecar--publish "run"
                     (append (list :phase "async" :status "running")
                             (sidecar--run-fields run))))
          (let ((exit (plist-get run :exit)))
            (sidecar--run-end
             run
             (if (and exit (not (eql exit 0))) "error" "done")
             :exit exit
             :stderr (sidecar--cap (plist-get run :stderr))
             :output (sidecar--cap
                      (or (and (plist-get run :inserted)
                               (sidecar--results-text pos))
                          (and value (format "%s" value)))))))
        value))))

(defun sidecar--before-async-register (&optional session &rest _)
  "Before `org-babel-comint-async-register': the run in progress is async,
in SESSION."
  (when sidecar--run
    (setq sidecar--run (plist-put sidecar--run :async t))
    (setq sidecar--run (plist-put sidecar--run :session
                                  (and session (get-buffer session))))))

(defun sidecar--before-error-notify (exit-code stderr)
  "Before `org-babel-eval-error-notify': keep EXIT-CODE and STDERR."
  (when sidecar--run
    (setq sidecar--run (plist-put sidecar--run :exit exit-code))
    (setq sidecar--run (plist-put sidecar--run :stderr stderr))))

(defun sidecar--around-async-filter (orig &rest args)
  "Around `org-babel-comint-async-filter': results it inserts are async."
  (let ((sidecar--in-async-filter t)
        (sidecar--run nil))
    (apply orig args)))

(defun sidecar--pending-here ()
  "The async run waiting on the block at point, removed from the list."
  (let* ((head (ignore-errors (org-babel-where-is-src-block-head)))
         (entry (and head
                     (cl-find-if (lambda (e)
                                   (and (eq (marker-buffer (car e))
                                            (current-buffer))
                                        (= (car e) head)))
                                 ;; the oldest first
                                 (reverse sidecar--pending-async)))))
    (setq sidecar--pending-async
          (cl-remove-if (lambda (e)
                          (or (eq e entry)
                              (not (buffer-live-p (marker-buffer (car e))))))
                        sidecar--pending-async))
    entry))

(defun sidecar--around-insert-result (orig &rest args)
  "Around `org-babel-insert-result': the change is the run's, not the
operator's, and an async run ends here."
  (let ((pending (and sidecar--in-async-filter (sidecar--pending-here))))
    (prog1 (let ((sidecar--cause 'run))
             (apply orig args))
      (when sidecar--run
        (setq sidecar--run (plist-put sidecar--run :inserted t)))
      (when pending
        (sidecar--run-end (cdr pending) "done"
                          :async t
                          :output (sidecar--cap
                                   (sidecar--results-text (car pending))))
        (set-marker (car pending) nil)))))

;;;; ---------------------------------------------------------------- stalled async runs

;; ob-comint types three things into the session: an echo of a start
;; marker, the block, and an echo of an end marker.  The result arrives
;; when the end marker is printed.  A command of the block that reads its
;; standard input (`podman compose run', `ssh', `read') takes the echo of
;; the end marker as its input, and then the result never arrives, though
;; the block is over.  A session that is killed does the same.

(defun sidecar--async-marker (kind uuid)
  "A regexp for ob-comint's KIND marker, start or end, of the run UUID,
as the session prints it: the line ends there.  In the input that was
typed, a quote follows."
  (format "ob_comint_async_[a-z]+_%s_%s$" kind (regexp-quote uuid)))

(defun sidecar--async-printed (session uuid)
  "What SESSION printed since the start marker of the run UUID, or nil."
  (when (buffer-live-p session)
    (with-current-buffer session
      (save-excursion
        (save-match-data
          (goto-char (point-max))
          (when (re-search-backward (sidecar--async-marker "start" uuid) nil t)
            (forward-line 1)
            (buffer-substring-no-properties (point) (point-max))))))))

(defun sidecar--async-end-input (session uuid)
  "The line typed into SESSION to print the end marker of the run UUID."
  (with-current-buffer session
    (save-excursion
      (save-match-data
        (goto-char (point-max))
        (when (re-search-backward
               (format "ob_comint_async_[a-z]+_end_%s." (regexp-quote uuid))
               nil t)
          (forward-line 0)
          (when (looking-at comint-prompt-regexp)
            (goto-char (match-end 0)))
          (buffer-substring-no-properties (point) (line-end-position)))))))

(defun sidecar--async-state (run)
  "What the session of the async RUN does: `gone', `idle' or nil.
`idle' is at its prompt with nothing running, the run's start marker
printed and its end marker not.  Nil when that cannot be told."
  (let* ((session (plist-get run :session))
         (uuid (plist-get run :uuid))
         (proc (and (buffer-live-p session) (get-buffer-process session))))
    (cond
     ((not (and session uuid)) nil)
     ((not (and proc (process-live-p proc))) 'gone)
     (t
      (with-current-buffer session
        (save-excursion
          (save-match-data
            (goto-char (point-max))
            (forward-line 0)
            (and (looking-at comint-prompt-regexp)
                 (= (match-end 0) (point-max))
                 ;; a remote shell is no child of this Emacs
                 (or (file-remote-p default-directory)
                     (not (process-running-child-p proc)))
                 (re-search-backward (sidecar--async-marker "start" uuid)
                                     nil t)
                 (not (re-search-forward (sidecar--async-marker "end" uuid)
                                         nil t))
                 'idle))))))))

(defun sidecar--async-nudge (entry)
  "Send the end marker of the async run of ENTRY to its session again."
  (let* ((run (cdr entry))
         (session (plist-get run :session))
         (line (sidecar--async-end-input session (plist-get run :uuid))))
    (setcdr entry (plist-put run :nudged t))
    (when line
      (comint-send-string (get-buffer-process session) (concat line "\n"))
      (let ((text (format "%s finished without its end marker, which was \
sent again: a command of the block read the session's input.  Give that \
command </dev/null."
                          (or (plist-get run :name) "A block"))))
        (message "sidecar: %s" text)
        (sidecar--publish "problem" :kind "warning" :level ":warning"
                          :source "sidecar"
                          :file (plist-get run :file)
                          :line (plist-get run :line)
                          :message text)))))

(defun sidecar--async-check ()
  "End the async runs whose session is gone, and nudge the stalled ones."
  (dolist (entry (copy-sequence sidecar--pending-async))
    (let* ((run (cdr entry))
           (session (plist-get run :session))
           (state (ignore-errors (sidecar--async-state run))))
      (cond
       ((not (buffer-live-p (marker-buffer (car entry))))
        (setq sidecar--pending-async (delq entry sidecar--pending-async)))
       ((eq state 'gone)
        (setq sidecar--pending-async (delq entry sidecar--pending-async))
        (sidecar--run-end run "error"
                          :async t
                          :error "The session ended before the result arrived"
                          :output (sidecar--cap
                                   (sidecar--async-printed
                                    session (plist-get run :uuid))))
        (set-marker (car entry) nil))
       ((plist-get run :nudged))
       ((not (eq state 'idle))
        (setcdr entry (plist-put run :quiet nil)))
       (t
        (let ((tick (buffer-chars-modified-tick session))
              (quiet (plist-get run :quiet)))
          (cond
           ((not (eql tick (car quiet)))
            (setcdr entry (plist-put run :quiet (cons tick (float-time)))))
           ((>= (- (float-time) (cdr quiet)) sidecar-async-stall-seconds)
            (sidecar--async-nudge entry))))))))
  (unless sidecar--pending-async
    (sidecar--async-unwatch)))

(defun sidecar--async-watch ()
  "Watch the sessions of the pending async runs."
  (unless sidecar--async-timer
    (setq sidecar--async-timer
          (run-with-timer 1 1 (lambda ()
                                (with-demoted-errors "sidecar: %S"
                                  (sidecar--async-check)))))))

(defun sidecar--async-unwatch ()
  "Stop watching the sessions of the pending async runs."
  (when sidecar--async-timer
    (cancel-timer sidecar--async-timer)
    (setq sidecar--async-timer nil)))

;;;; ---------------------------------------------------------------- terminal runs

;; devops.el's `devops-run-in-terminal' sends a block to a terminal, past
;; `org-babel-execute-src-block': nothing lands under #+RESULTS.  It tells
;; `devops-terminal-run-functions' the start and the end of such a run.

(defvar devops-terminal-run-functions)

(defvar sidecar--terminal-runs nil
  "The terminal runs in progress, as (ID . RUN), ID devops.el's.")

(defun sidecar--on-terminal-run (event run)
  "On `devops-terminal-run-functions': the gate, then the run's events.
EVENT is `start' or `end', and RUN devops.el's plist of the run."
  (pcase event
    ('start
     (let ((pos (plist-get run :pos)))
       (setq pos (if (markerp pos) (marker-position pos) pos))
       (sidecar--gate pos)
       (when (and sidecar--clients pos (sidecar--notebook-p))
         (push (cons (plist-get run :id)
                     (sidecar--start-run
                      pos (save-excursion
                            (goto-char pos)
                            (org-babel-get-src-block-info 'no-eval))))
               sidecar--terminal-runs))))
    ('end
     (when-let* ((entry (assq (plist-get run :id) sidecar--terminal-runs)))
       (setq sidecar--terminal-runs (delq entry sidecar--terminal-runs))
       (let ((exit (plist-get run :exit))
             (error (plist-get run :error)))
         (sidecar--run-end (cdr entry)
                           (if (or error (and exit (not (eql exit 0))))
                               "error"
                             "done")
                           :terminal t
                           :exit exit
                           :error error
                           :output (sidecar--cap (plist-get run :output))))))))

;;;; ---------------------------------------------------------------- buffers

(defun sidecar--buffer-event (event &rest fields)
  "Tell EVENT about the current buffer, when it is a notebook."
  (when (and sidecar--clients (sidecar--notebook-p))
    (apply #'sidecar--publish event
           :file (sidecar--file) :buffer (buffer-name)
           :modified (and (buffer-modified-p) t)
           fields)))

(defun sidecar--on-first-change ()
  (when (and sidecar--clients (not sidecar--cause) (sidecar--notebook-p))
    (sidecar--buffer-event "modify" :line (line-number-at-pos (point) t)
                           :outline (sidecar--outline (point)))))

(defun sidecar--on-save () (sidecar--buffer-event "save"))
(defun sidecar--on-revert () (sidecar--buffer-event "revert"))
(defun sidecar--on-open () (sidecar--buffer-event "open"))

(defun sidecar--on-kill ()
  (when (sidecar--notebook-p)
    (sidecar--buffer-event "kill")
    (let ((base (or (buffer-base-buffer) (current-buffer))))
      (when (and (eq base (current-buffer)) (gethash base sidecar--attached))
        (sidecar--detach-buffer base)))))

(defun sidecar--on-focus ()
  "Tell where the operator is, when that is a notebook and has changed."
  (when sidecar--clients
    (let ((buffer (window-buffer (selected-window))))
      (when (sidecar--notebook-p buffer)
        (with-current-buffer buffer
          (let ((place (cons (sidecar--file)
                             (line-number-at-pos (window-point) t))))
            (unless (equal place sidecar--focus)
              (setq sidecar--focus place)
              (sidecar--publish "focus" :file (car place) :line (cdr place)
                                :outline (sidecar--outline (window-point))))))))))

(defun sidecar--on-warning (type message &optional level &rest _)
  "Before `display-warning': tell the sidecar."
  (when sidecar--clients
    (sidecar--publish "problem" :kind "warning"
                      :level (format "%s" (or level :warning))
                      :source (format "%s" type)
                      :message (format "%s" message))))

(defconst sidecar--quiet-errors
  '(quit beginning-of-buffer end-of-buffer beginning-of-line end-of-line
    buffer-read-only text-read-only minibuffer-quit user-error)
  "Signals that are not worth a line in the console.")

(defun sidecar--on-command-error (data _context _caller)
  "Before `command-error-function': tell of an error in a notebook."
  (when (and sidecar--clients
             (not (equal data sidecar--last-error))
             (not (memq (car-safe data) sidecar--quiet-errors))
             (sidecar--notebook-p))
    (sidecar--publish "problem" :kind "error"
                      :file (sidecar--file)
                      :line (line-number-at-pos (point) t)
                      :source (format "%s" (car-safe data))
                      :message (error-message-string data)))
  (setq sidecar--last-error nil))

(defun sidecar-buffers ()
  "The notebooks open in this Emacs, as a vector of maps."
  (vconcat
   (delq nil
         (mapcar
          (lambda (buffer)
            (when (and (not (buffer-base-buffer buffer))
                       (sidecar--notebook-p buffer))
              (with-current-buffer buffer
                (list :file (sidecar--file)
                      :buffer (buffer-name)
                      :modified (and (buffer-modified-p) t)
                      :attached (vconcat (sidecar--agents buffer))
                      :agent-text (sidecar--any-agent-text-p)))))
          (buffer-list)))))

(defun sidecar--buffer (file)
  "The buffer visiting FILE, or nil."
  (or (find-buffer-visiting file)
      (get-file-buffer file)))

(defun sidecar-text (file)
  "The text Emacs holds for FILE, unsaved edits included, or nil."
  (when-let* ((buffer (sidecar--buffer file)))
    (with-current-buffer buffer
      (save-restriction
        (widen)
        (list :text (buffer-substring-no-properties (point-min) (point-max))
              :tick (buffer-chars-modified-tick)
              :modified (and (buffer-modified-p) t))))))

(defun sidecar-visit (file &optional line)
  "Show FILE in the selected window, at LINE."
  (let ((buffer (find-file-noselect file)))
    (pop-to-buffer buffer '((display-buffer-reuse-window
                             display-buffer-same-window)))
    (when line
      (widen)
      (goto-char (point-min))
      (forward-line (1- line))
      (when (derived-mode-p 'org-mode)
        (ignore-errors (org-reveal)))
      (ignore-errors (recenter)))
    (when (display-graphic-p)
      (ignore-errors (select-frame-set-input-focus (selected-frame))))
    t))

;;;; ---------------------------------------------------------------- attachments
;;
;; An attached buffer's text goes to the sidecar soon after each change,
;; with who made the changes, and the sidecar may apply to it the edits
;; of its agents: one agent per role, each under its own name.

(defun sidecar--agents (&optional buffer)
  "The agents BUFFER is attached to: a list of plists with :name, :role
and :result-only."
  (let ((buffer (or buffer (current-buffer))))
    (plist-get (gethash (or (buffer-base-buffer buffer) buffer)
                        sidecar--attached)
               :agents)))

(defun sidecar--mode-line ()
  "What the mode line says in an attached buffer, or one with agent text.
Each agent is there as ROLE:NAME, with `!' while text of its role is not
accepted."
  (let* ((agents (sidecar--agents))
         (pending (and (derived-mode-p 'org-mode) (sidecar--text-roles)))
         (entry (lambda (text unaccepted)
                  (if unaccepted
                      (concat (propertize text 'face 'warning) "!")
                    (propertize text 'face 'success)))))
    (when (or agents pending)
      (concat
       " "
       (string-join
        (append
         (mapcar (lambda (a)
                   (funcall entry
                            (format "%s:%s" (plist-get a :role)
                                    (plist-get a :name))
                            (member (plist-get a :role) pending)))
                 agents)
         ;; text of an agent that is not attached any more
         (when (cl-set-difference
                pending (mapcar (lambda (a) (plist-get a :role)) agents)
                :test #'equal)
           (list (funcall entry "agent text" t))))
        " ")))))

(defconst sidecar--mode-line-entry '(:eval (sidecar--mode-line)))

(unless (member sidecar--mode-line-entry mode-line-misc-info)
  (setq mode-line-misc-info
        (append mode-line-misc-info (list sidecar--mode-line-entry))))

(defun sidecar--send-text (buffer)
  "Send BUFFER's text to the sidecar, with the causes of its changes.
An agent's edit is the cause `agent', and :agents has the roles of the
agents whose edits these are."
  (when (buffer-live-p buffer)
    (when-let* ((att (gethash buffer sidecar--attached)))
      (with-current-buffer buffer
        (let ((causes (or (plist-get att :causes) '(operator)))
              (timer (plist-get att :timer)))
          (when (timerp timer) (cancel-timer timer))
          (puthash buffer (plist-put (plist-put att :causes nil) :timer nil)
                   sidecar--attached)
          (save-restriction
            (widen)
            (sidecar--publish
             "text"
             :file (sidecar--file)
             :tick (buffer-chars-modified-tick)
             :modified (and (buffer-modified-p) t)
             :causes (vconcat (delete-dups
                               (mapcar (lambda (c)
                                         (if (stringp c) "agent" (symbol-name c)))
                                       causes)))
             :agents (vconcat (seq-filter #'stringp causes))
             :text (buffer-substring-no-properties (point-min)
                                                   (point-max)))))))))

(defun sidecar--after-change (&rest _)
  "Note who changed an attached buffer, and send its text shortly."
  (let* ((buffer (or (buffer-base-buffer) (current-buffer)))
         (att (gethash buffer sidecar--attached)))
    (when att
      (let ((causes (plist-get att :causes))
            (cause (cond ((eq sidecar--cause 'agent)
                          (or sidecar--writer sidecar-default-role))
                         (sidecar--cause)
                         (t 'operator))))
        (unless (member cause causes)
          (setq att (plist-put att :causes (cons cause causes))))
        (unless (plist-get att :timer)
          (setq att (plist-put att :timer
                               (run-with-timer 0.3 nil #'sidecar--send-text
                                               buffer))))
        (puthash buffer att sidecar--attached)))))

(defun sidecar-attach (file name &optional role result-only)
  "Attach the buffer visiting FILE to the agent NAME; return its text.
ROLE is the agent's role, default `sidecar-default-role'.  A buffer has
one agent per role at most: another agent in ROLE is refused, and NAME
attached again takes its own place.  With RESULT-ONLY the agent's one
edit is `result': `append' and `replace' are refused.  The file is opened
if no buffer visits it."
  (let ((buffer (or (sidecar--buffer file) (find-file-noselect file)))
        (role (or role sidecar-default-role)))
    (with-current-buffer buffer
      (unless (derived-mode-p 'org-mode)
        (error "sidecar: %s is not an org buffer" file))
      (let* ((att (or (gethash buffer sidecar--attached)
                      (list :agents nil :causes nil :timer nil)))
             (others (cl-remove name (plist-get att :agents) :test #'equal
                                :key (lambda (a) (plist-get a :name))))
             (holder (cl-find role others :test #'equal
                              :key (lambda (a) (plist-get a :role)))))
        (when holder
          (error "sidecar: %s has the %s agent %s; a notebook has one agent \
per role" file role (plist-get holder :name)))
        (puthash buffer
                 (plist-put att :agents
                            (append others
                                    (list (append (list :name name :role role)
                                                  (and result-only
                                                       (list :result-only t))))))
                 sidecar--attached))
      (add-hook 'after-change-functions #'sidecar--after-change)
      (force-mode-line-update)
      (sidecar-text file))))

(defun sidecar--detach-buffer (buffer &optional name)
  "End BUFFER's attachment to the agent NAME, or to all of its agents."
  (when-let* ((att (gethash buffer sidecar--attached)))
    (let ((left (and name
                     (cl-remove name (plist-get att :agents) :test #'equal
                                :key (lambda (a) (plist-get a :name))))))
      (if left
          (puthash buffer (plist-put att :agents left) sidecar--attached)
        (when (timerp (plist-get att :timer))
          (cancel-timer (plist-get att :timer)))
        (remhash buffer sidecar--attached)
        (when (zerop (hash-table-count sidecar--attached))
          (remove-hook 'after-change-functions #'sidecar--after-change))))
    (force-mode-line-update t)))

(defun sidecar-detach (file &optional name)
  "Detach the buffer visiting FILE from the agent NAME, or from all of them.
Agent text stays marked."
  (when-let* ((buffer (sidecar--buffer file)))
    (sidecar--detach-buffer buffer name)
    t))

;;;; ---------------------------------------------------------------- edits

(defun sidecar--count (text)
  "How many times TEXT occurs in the buffer, without overlap."
  (save-excursion
    (goto-char (point-min))
    (let ((n 0))
      (while (search-forward text nil t) (cl-incf n))
      n)))

(defun sidecar--subtree-end (path)
  "The end of the subtree whose outline path is PATH, a list of headings."
  (let ((pos (condition-case nil
                 (org-find-olp path t)
               (error nil))))
    (unless pos
      (error "no heading %s; the headings are read from the notebook as it is now"
             (mapconcat #'identity path " / ")))
    (save-excursion
      (goto-char pos)
      (org-end-of-subtree t t)
      (point))))

(defun sidecar--whole-lines (beg end new)
  "The lines BEG..END would be part of once it holds NEW."
  (concat (buffer-substring-no-properties
           (save-excursion (goto-char beg) (line-beginning-position)) beg)
          new
          (buffer-substring-no-properties
           end (save-excursion (goto-char end) (line-end-position)))))

(defun sidecar--write (beg end new)
  "Replace BEG..END with NEW as the agent; return where NEW starts.
Signals, changing nothing, if NEW may not be written."
  (when-let* ((why (or (sidecar--refusal (sidecar--whole-lines beg end new))
                       (sidecar--first-lines-refusal beg new))))
    (error "refused: %s" why))
  (let ((sidecar--cause 'agent))
    (goto-char beg)
    (delete-region beg end)
    (insert new)
    (sidecar--mark beg (point))
    (setq sidecar--written (cons beg (point)))
    beg))

(defun sidecar--replace (old new)
  "Replace the one occurrence of OLD with NEW; return where the change starts.
Only what differs between them is written."
  (when (string-empty-p old)
    (error "the old text is empty"))
  (pcase (sidecar--count old)
    (0 (error "the old text is not in the notebook; it may have changed, \
read it again"))
    (1 nil)
    (n (error "the old text occurs %d times; give more of the text around it" n)))
  (goto-char (point-min))
  (search-forward old)
  (let* ((start (match-beginning 0))
         (prefix (let ((d (compare-strings old nil nil new nil nil)))
                   (if (eq d t) (length old) (1- (abs d)))))
         (max-suffix (- (min (length old) (length new)) prefix))
         (suffix 0))
    (while (and (< suffix max-suffix)
                (eq (aref old (- (length old) suffix 1))
                    (aref new (- (length new) suffix 1))))
      (cl-incf suffix))
    (sidecar--write (+ start prefix)
                    (+ start (- (length old) suffix))
                    (substring new prefix (- (length new) suffix)))))

(defun sidecar--append (path text)
  "Add TEXT at the end of the subtree PATH, or of the buffer when PATH is nil."
  (let* ((pos (if path (sidecar--subtree-end path) (point-max)))
         (text (concat (if (string-suffix-p "\n" text) text (concat text "\n")))))
    (goto-char pos)
    ;; onto a line of its own, one blank line after what is there
    (skip-chars-backward " \t\n")
    (let ((at (point))
          (gap (if (bobp) "" "\n\n")))
      (sidecar--write at pos
                      (concat gap text (if (< pos (point-max)) "\n" "")))
      ;; where the text itself starts, after the blank line before it
      (+ at (length gap)))))

;; A result is the one write of an agent that is attached to write results
;; only.  It is plain text after the heading's last :AGENT: drawer, or
;; :OPERATOR: drawer that is not an open question, with no markup of its
;; own: the overlay that marks it carries `sidecar-result', the heading's
;; CUSTOM_ID, until the text is accepted or changed.  Until then the next
;; result replaces it; afterwards it is the operator's, and stays.

(defun sidecar--heading-by-id (id)
  "The position of the one heading whose CUSTOM_ID is ID."
  (let ((case-fold-search t)
        found)
    (save-excursion
      (goto-char (point-min))
      (while (re-search-forward
              (format "^[ \t]*:CUSTOM_ID:[ \t]+%s[ \t]*$" (regexp-quote id))
              nil t)
        (save-excursion
          (beginning-of-line)
          (when (and (org-at-property-p)
                     (equal (org-entry-get (point) "CUSTOM_ID") id))
            (org-back-to-heading t)
            (cl-pushnew (point) found)))))
    (pcase (length found)
      (0 (error "no heading has the CUSTOM_ID %s" id))
      (1 (car found))
      (n (error "%d headings have the CUSTOM_ID %s" n id)))))

(defun sidecar--agent-drawer-end (beg end)
  "The end of the last drawer to the agent in BEG..END, or nil.
That is the start of the line after its :END:.  A drawer to the agent is
an :AGENT: drawer, or an :OPERATOR: drawer the operator wrote, answered
or accepted: not one still as an agent wrote it."
  (let ((case-fold-search t)
        found)
    (save-excursion
      (goto-char beg)
      (while (re-search-forward "^[ \t]*:\\(AGENT\\|OPERATOR\\):[ \t]*$" end t)
        (let ((operator (string-equal-ignore-case (match-string 1) "OPERATOR")))
          (save-excursion
            (beginning-of-line)
            (let ((el (org-element-at-point)))
              ;; not one quoted in a block, nor one that a result holds
              (when (and (eq (org-element-type el) 'drawer)
                         (not (get-char-property (point) 'sidecar-result)))
                (let ((after (sidecar--drawer-after)))
                  (unless (and operator
                               (sidecar--question-overlays (point) after))
                    (setq found after)))))))))
    found))

(defun sidecar--below (level text)
  "TEXT with its headings moved down, if need be, to be below LEVEL.
They keep their levels relative to each other."
  (let ((top nil))
    (with-temp-buffer
      (insert text)
      (goto-char (point-min))
      (while (re-search-forward "^\\(\\*+\\) " nil t)
        (let ((n (length (match-string 1))))
          (setq top (if top (min top n) n))))
      (when (and top (<= top level))
        (goto-char (point-min))
        (while (re-search-forward "^\\*+ " nil t)
          (goto-char (match-beginning 0))
          (insert (make-string (- (1+ level) top) ?*))
          (forward-line 1)))
      (buffer-string))))

(defun sidecar--result (id text)
  "Write TEXT as the result of the heading whose CUSTOM_ID is ID.
It goes right after the heading's last :AGENT: drawer, or :OPERATOR:
drawer that is not an open question.  A result this
agent wrote after that drawer is replaced, if it was neither accepted nor
changed since.  Headings in TEXT go below the heading."
  (unless (and (stringp id) (stringp text))
    (error "a result has an id and a text"))
  (let* ((head (sidecar--heading-by-id id))
         (level (save-excursion (goto-char head) (org-current-level)))
         ;; the heading's own text, without its subheadings
         (stop (save-excursion (goto-char head) (outline-next-heading) (point)))
         (drawer (or (sidecar--agent-drawer-end head stop)
                     (error "the heading %s has no :AGENT: drawer, \
nor an :OPERATOR: one from the operator" id)))
         (old (cl-find-if
               (lambda (o)
                 (and (equal (overlay-get o 'sidecar-result) id)
                      (equal (sidecar--role o) sidecar--writer)
                      ;; it may start with the newline the drawer lacked
                      (<= (1- drawer) (overlay-start o) stop)))
               (overlays-in head (point-max))))
         (beg (if old (overlay-start old) drawer))
         (end (if old (overlay-end old) drawer))
         (new (concat
               ;; the drawer's :END: may be the last line, unterminated
               (if (eq (char-before beg) ?\n) "" "\n")
               (sidecar--below level (string-trim-right text "[ \t\n]+"))
               "\n"
               ;; apart from the text after it
               (if (or (= end (point-max))
                       (save-excursion (goto-char end) (looking-at-p "[ \t]*$\\|\\*+ ")))
                   "" "\n"))))
    (sidecar--write beg end new)
    (dolist (o (sidecar--agent-overlays beg (+ beg (length new))))
      (when (and (= (overlay-start o) beg)
                 (= (overlay-end o) (+ beg (length new))))
        (overlay-put o 'sidecar-result id)))
    ;; where the text itself starts
    (if (eq (aref new 0) ?\n) (1+ beg) beg)))

(defun sidecar-apply-edit (file edit &optional name)
  "Apply EDIT, a map from the agent NAME, to the attached buffer visiting FILE.
EDIT has :op, \"replace\" (with :old and :new), \"append\" (with :text
and maybe :under, a vector of headings) or \"result\" (with :id, a
CUSTOM_ID, and :text).  An agent attached to write results only may ask
for \"result\" and nothing else.  Returns a map with :line, where
the change starts.  One undo undoes it.  What it writes is marked as the
text of NAME's role.  NAME may be left out while the buffer has one agent."
  (let* ((buffer (sidecar--buffer file))
         (agents (and buffer (sidecar--agents buffer)))
         (agent (if name
                    (cl-find name agents :test #'equal
                             :key (lambda (a) (plist-get a :name)))
                  (and (null (cdr agents)) (car agents)))))
    (unless agent
      (error (if (and agents (not name))
                 "the notebook has several agents, and the edit does not say whose it is"
               "the notebook is not attached")))
    (with-current-buffer buffer
      (when buffer-read-only
        (error "the notebook is read-only"))
      (let ((op (gethash :op edit))
            (sidecar--writer (plist-get agent :role))
            (sidecar--written nil)
            start)
        (when (and (plist-get agent :result-only) (not (equal op "result")))
          (error "refused: this agent writes results only: sidecar result --id CUSTOM_ID"))
        (save-excursion
          (save-restriction
            (widen)
            (setq start
                  (pcase op
                    ("replace" (sidecar--replace (gethash :old edit)
                                                 (gethash :new edit)))
                    ("append" (sidecar--append
                               (append (gethash :under edit) nil)
                               (gethash :text edit)))
                    ("result" (sidecar--result (gethash :id edit)
                                               (gethash :text edit)))
                    (_ (error "unknown edit %S" op))))
            (setq start (line-number-at-pos start t))))
        (sidecar--send-text buffer)
        (sidecar--run-hook 'sidecar-text-written-functions
                           (car sidecar--written) (cdr sidecar--written)
                           sidecar--writer)
        (list :line start
              :tick (buffer-chars-modified-tick))))))

;;;; ---------------------------------------------------------------- install

(advice-add 'org-babel-execute-src-block :around #'sidecar--around-execute)
(add-hook 'devops-terminal-run-functions #'sidecar--on-terminal-run)

;; Marks made by a sidecar.el from before `sidecar-unaccepted' are not
;; watched yet.
(dolist (buffer (buffer-list))
  (with-current-buffer buffer
    (when (and (not (buffer-base-buffer)) (sidecar--any-agent-text-p))
      (sidecar--unaccepted-watch))))

(defun sidecar--hooks (on)
  "Start or stop reporting to the sidecars."
  (if on
      (progn
        (advice-add 'org-babel-comint-async-register :before
                    #'sidecar--before-async-register)
        (advice-add 'org-babel-eval-error-notify :before
                    #'sidecar--before-error-notify)
        (advice-add 'org-babel-comint-async-filter :around
                    #'sidecar--around-async-filter)
        (advice-add 'org-babel-insert-result :around
                    #'sidecar--around-insert-result)
        (advice-add 'display-warning :before #'sidecar--on-warning)
        (add-function :before command-error-function
                      #'sidecar--on-command-error)
        (add-hook 'first-change-hook #'sidecar--on-first-change)
        (add-hook 'after-save-hook #'sidecar--on-save)
        (add-hook 'find-file-hook #'sidecar--on-open)
        (add-hook 'kill-buffer-hook #'sidecar--on-kill)
        (unless sidecar--focus-timer
          (setq sidecar--focus-timer
                (run-with-idle-timer 0.4 t #'sidecar--on-focus))))
    (advice-remove 'org-babel-comint-async-register
                   #'sidecar--before-async-register)
    (advice-remove 'org-babel-eval-error-notify
                   #'sidecar--before-error-notify)
    (advice-remove 'org-babel-comint-async-filter
                   #'sidecar--around-async-filter)
    (advice-remove 'org-babel-insert-result #'sidecar--around-insert-result)
    (advice-remove 'display-warning #'sidecar--on-warning)
    (remove-function command-error-function #'sidecar--on-command-error)
    (remove-hook 'first-change-hook #'sidecar--on-first-change)
    (remove-hook 'after-save-hook #'sidecar--on-save)
    (remove-hook 'find-file-hook #'sidecar--on-open)
    (remove-hook 'kill-buffer-hook #'sidecar--on-kill)
    (when sidecar--focus-timer
      (cancel-timer sidecar--focus-timer)
      (setq sidecar--focus-timer nil))
    (sidecar--async-unwatch)
    (setq sidecar--focus nil)
    ;; nobody is left to apply an agent's edits
    (maphash (lambda (buffer _) (sidecar--detach-buffer buffer))
             (copy-hash-table sidecar--attached))))

(defun sidecar--cleanup (conn)
  "A podless cleanup function: the sidecar on CONN is gone."
  (setq sidecar--clients (delete (podless-conn-id conn) sidecar--clients))
  (unless sidecar--clients
    (sidecar--hooks nil)))

(add-hook 'podless-connection-cleanup-functions #'sidecar--cleanup)

(defun sidecar-install (client)
  "Start reporting to the sidecar on the podless connection CLIENT, its id.
Returns a map about this Emacs."
  (cl-pushnew client sidecar--clients :test #'equal)
  (sidecar--hooks t)
  (list :version sidecar-version
        :emacs emacs-version
        :org (org-version)
        :devops (and (featurep 'devops) t)
        :server (bound-and-true-p server-name)))

(provide 'sidecar)
;;; sidecar.el ends here
