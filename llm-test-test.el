;;; llm-test-test.el --- Tests for llm-test -*- lexical-binding: t -*-

;;; Commentary:
;; Tests for the llm-test YAML parsing and runtime behavior.

;;; Code:

(require 'llm-test)
(require 'ert)
(require 'json)
(require 'seq)

(defun llm-test-test--selected-window (state)
  "Return the selected window object from parsed frame STATE."
  (let ((windows (alist-get "windows" state nil nil #'string=))
        (sel-num (alist-get "number"
                            (alist-get "selected-window" state nil nil #'string=)
                            nil nil #'string=)))
    (seq-find (lambda (window)
                (equal (alist-get "number" window nil nil #'string=) sel-num))
              windows)))

(defun llm-test-test--selected-window-contents (info)
  "Return the visible contents of the selected window from INFO's frame state.
The frame state JSON stores visual lines as a \"lines\" array; this
function concatenates them into a single string."
  (let ((state (json-parse-string
                (read (llm-test--eval-in-emacs info
                                               llm-test--frame-state-elisp))
                :object-type 'alist
                :array-type 'list)))
    (let ((lines (alist-get "lines"
                            (llm-test-test--selected-window state)
                            nil nil #'string=)))
      (when lines
        (mapconcat #'identity lines "")))))

(defun llm-test-test--testscripts-directory ()
  "Return the absolute path to the sample YAML test scripts."
  (expand-file-name "testscripts"
                    (file-name-directory (locate-library "llm-test"))))

(llm-test-register-tests (llm-test-test--testscripts-directory))

(ert-deftest llm-test-decision-literals-and-sample-text ()
  "The decision catalog should offer exact quoted input and sample text."
  (should (equal (llm-test--decision-literals
                  "Type \"alpha\" then \"alpha\" and \"beta\"")
                 '("alpha" "beta")))
  (should (equal (llm-test--decision-named-commands
                  "Enable text-mode and auto-fill-mode")
                 '(text-mode auto-fill-mode)))
  (cl-letf (((symbol-function 'llm-test--decision-key-actions)
             (lambda (_) nil)))
    (should (member '(text "sample text" "Type sample text")
                    (llm-test--decision-actions nil "Insert some text")))
    (let ((sample (seq-find
                   (lambda (action) (string-match-p "sample sentence"
                                                    (nth 2 action)))
                   (llm-test--decision-actions
                    nil "Type a sentence longer than 80 characters"))))
      (should (> (length (cadr sample)) 80))
      (should-not (string-match-p "\n" (cadr sample))))))

(ert-deftest llm-test-action-plan-parse-and-catalog ()
  "Parse instructions, user actions, and distinct assertions."
  (let ((plan (llm-test--parse-action-plan
               "{\"instructions\":\"Type then inspect\",\"actions\":[{\"kind\":\"buffer-input\",\"value\":\"Hello\",\"description\":\"Type greeting\"},{\"kind\":\"verify\",\"value\":\"Greeting visible\",\"description\":\"Inspect greeting\"}]}")))
    (should (equal (plist-get plan :instructions) "Type then inspect"))
    (should (equal (car (plist-get plan :actions))
                   '(buffer-input "Hello" "Type greeting")))))

(ert-deftest llm-test-input-plan-normalizes-the-declared-channel ()
  "One input kind follows the channel; legacy mismatches normalize too."
  (dolist (kind '("input" "buffer-input"))
    (let* ((response
            (format "{\"instructions\":\"Enter name\",\"actions\":[{\"kind\":\"%s\",\"value\":\"work\",\"description\":\"Type name\",\"context\":\"minibuffer\"},{\"kind\":\"verify\",\"value\":\"Selected\",\"description\":\"Check\"}]}" kind))
           (plan (llm-test--parse-action-plan response)))
      (should (eq (caar (plist-get plan :actions)) 'minibuffer-input))))
  (should-error
   (llm-test--parse-action-plan
    "{\"instructions\":\"Reply\",\"actions\":[{\"kind\":\"input\",\"value\":\"!\",\"description\":\"Reply\",\"context\":\"key-prompt\"}]}")))

(ert-deftest llm-test-minibuffer-input-strips-trailing-newlines ()
  "Trailing newlines on minibuffer input are stripped; bare newlines error."
  (let* ((response
          "{\"instructions\":\"Enter name\",\"actions\":[{\"kind\":\"input\",\"value\":\"fill-column\\n\",\"description\":\"Type name\",\"context\":\"minibuffer\"},{\"kind\":\"verify\",\"value\":\"Done\",\"description\":\"Check\"}]}")
         (plan (llm-test--parse-action-plan response)))
    (should (equal (car (plist-get plan :actions))
                   '(minibuffer-input "fill-column" "Type name"))))
  (should-error
   (llm-test--parse-action-plan
    "{\"instructions\":\"Confirm\",\"actions\":[{\"kind\":\"input\",\"value\":\"\\n\",\"description\":\"Confirm\",\"context\":\"minibuffer\"},{\"kind\":\"verify\",\"value\":\"Done\",\"description\":\"Check\"}]}")))

(ert-deftest llm-test-catalog-key-reply-uses-the-active-reader ()
  "A one-key recovery reply uses the live key reader's channel."
  (cl-letf (((symbol-function 'llm-test--decision-frame)
             (lambda (_) "{\"input-request\":\"Replace?\"}")))
    (let ((actions
           (llm-test--validated-catalog-actions
            'emacs nil
            '(((kind . "key") (value . "!") (description . "Replace all")
               (context . "buffer"))))))
      (should (equal (nth 4 (car actions)) "key-prompt")))))

(ert-deftest llm-test-action-plan-request-uses-kind-enum-schema ()
  "The chat planner should request a structured catalog of known kinds."
  (let ((prompt nil)
        (response
         "{\"instructions\":\"Inspect\",\"actions\":[{\"kind\":\"verify\",\"value\":\"done\",\"description\":\"Check\"}]}"))
    (cl-letf (((symbol-function 'llm-chat-async)
               (lambda (_provider request success _error &rest _)
                 (setq prompt request)
                 (funcall success response)
                 nil))
              ((symbol-function 'llm-capabilities)
               (lambda (_) '(json-response))))
	     (should (llm-test--plan-decision-actions nil "setup" "test")))
    (let* ((schema (llm-chat-prompt-response-format prompt))
           (properties (plist-get schema :properties))
           (stages (plist-get properties :stages))
           (actions (plist-get
                     (plist-get (plist-get stages :items) :properties) :actions))
           (kinds (append (plist-get
                           (plist-get (plist-get (plist-get actions :items)
                                                :properties) :kind) :enum) nil)))
      (should (equal kinds '("command" "key" "buffer-input" "minibuffer-input")))
      (should (stringp (json-serialize schema))))))

(ert-deftest llm-test-stage-plan-preserves-repeated-actions ()
  "The same key at two points in a procedure remains two occurrences."
  (let* ((plan (llm-test--parse-action-plan
                "{\"instructions\":\"Move twice\",\"stages\":[{\"goal\":\"At third line\",\"actions\":[{\"kind\":\"key\",\"value\":\"C-n\",\"description\":\"Next line\",\"optional\":false},{\"kind\":\"key\",\"value\":\"C-n\",\"description\":\"Next line\",\"optional\":false},{\"kind\":\"verify\",\"value\":\"At third line\",\"description\":\"Check point\",\"optional\":false}]}]}"))
         (actions (plist-get (car (plist-get plan :stages)) :actions)))
    (should (= (length actions) 3))
    (should (equal (car actions) (cadr actions)))))

(ert-deftest llm-test-stage-checks-precede-later-mutations ()
  "Intermediate evidence is checked before the next milestone changes it."
  (let ((answers '(execute v0 execute v0))
        (executed nil) (contexts nil))
    (cl-letf (((symbol-function 'llm-test--eval-in-emacs)
               (lambda (&rest _) "\"{\\\"minibuffer\\\":{\\\"active\\\":false}}\""))
              ((symbol-function 'llm-test--decision-act)
               (lambda (_ action) (push (cadr action) executed) "typed"))
              ((symbol-function 'llm-decide)
               (lambda (_ questions context)
                 (push context contexts)
                 (if (llm-question-bool-p (car questions))
                     (mapcar (lambda (q)
                               (cons (llm-question-name q)
                                     (make-llm-decision-bool :confidence 0.95)))
                             questions)
                   (list (cons (llm-question-name (car questions))
                               (make-llm-decision-choice
                                :choice (pop answers) :confidence 0.95)))))))
	     (let ((result
		    (llm-test--run-decision-test
		     nil nil "" ""
		     '(:instructions "Visit alpha then beta"
				     :stages ((:goal "Alpha selected"
						     :actions ((buffer-input "alpha" "Type" nil)
							       (verify "Alpha visible" "Check" nil)))
					      (:goal "Beta selected"
						     :actions ((buffer-input "beta" "Type" nil)
							       (verify "Beta visible" "Check" nil))))))))
               (should (llm-test-result-passed-p result))
               (should (equal (reverse executed) '("alpha" "beta")))
        (should (= (length contexts) 4))
               (should (string-match-p "Verify.*Alpha visible" (car contexts)))))))

(ert-deftest llm-test-free-catalog-filters-context-and-keeps-alternatives ()
  "The decision agent can choose alternatives, without mistyping into a prompt."
  (cl-letf (((symbol-function 'llm-test--decision-key-actions)
             (lambda (_) '(("C-n" . "next-line")
                           ("C-p" . "previous-line")
                           ("M-:" . "eval-expression")))))
    (let* ((stage '(:actions ((command next-line "Move" nil "buffer")
                             (buffer-input "body" "Type" nil "buffer")
                             (minibuffer-input "reply" "Reply" nil "minibuffer")
                             (key "y" "Confirm" nil "key-prompt"))))
           (buffer (llm-test--free-action-catalog nil stage nil nil))
           (mini (llm-test--free-action-catalog
                  nil stage nil '((minibuffer . ((active . t))))))
           (reader (llm-test--free-action-catalog
                    nil stage nil '((input-request . "Confirm?")))))
      (should (seq-some (lambda (a) (eq (car a) 'buffer-input)) buffer))
      (should-not (seq-some (lambda (a) (equal (cadr a) "C-n")) buffer))
      (should (seq-some (lambda (a) (equal (cadr a) "C-p")) buffer))
      (should-not (seq-some (lambda (a) (equal (cadr a) "M-:")) buffer))
      (should-not (seq-some (lambda (a) (eq (car a) 'buffer-input)) mini))
      (should (seq-some (lambda (a) (eq (car a) 'minibuffer-input)) mini))
      (should (equal reader '((key "y" "Confirm" nil "key-prompt")))))))

(ert-deftest llm-test-free-agent-can-choose-later-suggestion ()
  "A useful later suggestion can be chosen before a redundant earlier one."
  (let ((executed nil) (calls 0))
    (cl-letf (((symbol-function 'llm-test--eval-in-emacs)
               (lambda (&rest _) nil))
              ((symbol-function 'llm-test--decision-frame)
               (lambda (_) "{}"))
              ((symbol-function 'llm-test--decision-key-actions)
               (lambda (_) nil))
              ((symbol-function 'llm-test--decision-act)
               (lambda (_ a) (push (cadr a) executed) "typed"))
              ((symbol-function 'sit-for) (lambda (&rest _) nil))
              ((symbol-function 'llm-decide)
               (lambda (_ _ _)
                 (cl-incf calls)
                 (list (cons 'work (make-llm-decision-bool :confidence 0.95))
                       (cons 'verdict
                             (make-llm-decision-choice
                              :choice (if (= calls 1) 'continue 'verify)
                              :confidence 0.95))
                       (cons 'action
                             (make-llm-decision-choice
                              :choice 'a1 :confidence 0.95))))))
      (should
       (llm-test-result-passed-p
        (llm-test--run-free-decision-test
         nil nil "" ""
         '(:instructions "Type wanted"
           :stages ((:goal "Text entered"
                     :actions ((command beginning-of-buffer "Anchor" nil "buffer")
                               (buffer-input "wanted" "Type" nil "buffer")
                               (verify "Wanted visible" "Check" nil))))))))
      (should (equal executed '("wanted")))
      (should (= calls 2)))))

(ert-deftest llm-test-prerequisite-evidence-uses-current-ui-and-events ()
  "Prompt text and past actions cannot stand in for completed prerequisites."
  (let ((frame '((selected-window (number . 0) (buffer . "alpha"))
                 (windows . [((number . 0) (mode . "text-mode")
                              (minor-modes . ["fido-mode"]))])
                 (minibuffer (active . t)))))
    (should-not (llm-test--prerequisite-evidence-p
                 '(selected-buffer "alpha") frame nil))
    (setf (alist-get 'active (alist-get 'minibuffer frame)) nil)
    (should (llm-test--prerequisite-evidence-p
             '(selected-buffer "alpha") frame nil))
    (should-not (llm-test--prerequisite-evidence-p
                 '(selected-buffer "beta") frame nil))
    (should (llm-test--prerequisite-evidence-p
             '(mode-enabled "fido-mode") frame nil))
    (should (llm-test--prerequisite-evidence-p
             '(command "text-mode") frame
             '(key "M-t" "Mode" nil "buffer" text-mode)))
    (should-not (llm-test--prerequisite-evidence-p
                 '(command "text-mode") frame nil))))

(ert-deftest llm-test-stage-parser-retains-prerequisites-from-json ()
  "Native JSON symbol keys must retain typed requirements and empty lists."
  (dolist (requirements '("[]"
                          "[{\"kind\":\"selected-buffer\",\"value\":\"work\"}]"))
    (let* ((plan (llm-test--parse-action-plan
                  (concat "{\"instructions\":\"Test\",\"stages\":["
                          "{\"goal\":\"Work\",\"actions\":[],"
                          "\"checks\":[\"Work selected\"],\"requirements\":"
                          requirements "}]}")))
           (stage (car (plist-get plan :stages))))
      (should (plist-member stage :requirements))
      (when (string-prefix-p "[{" requirements)
        (should (equal (plist-get stage :requirements)
                       '((selected-buffer "work"))))))))

(ert-deftest llm-test-input-prerequisites-allow-visible-composition ()
  "Typing in pieces can satisfy a literal; pre-existing or transformed text cannot."
  (let ((frame '((selected-window (number . 0) (buffer . "work"))
                 (windows . [((number . 0) (lines . ["first\n" "second"]))]))))
    (should-not (llm-test--prerequisite-evidence-p
                 '(buffer-input "first\nsecond") frame nil))
    (should (llm-test--prerequisite-evidence-p
             '(buffer-input "first\nsecond") frame nil t))
    (setf (alist-get 'display-transformed
                    (aref (alist-get 'windows frame) 0)) t)
    (should-not (llm-test--prerequisite-evidence-p
                 '(buffer-input "first\nsecond") frame nil t))))

(ert-deftest llm-test-prerequisites-reject-mode-display-labels ()
  "A mode contract requires its native symbol name, not its mode-line label."
  (should-error
   (llm-test--parse-action-plan
    (concat "{\"instructions\":\"Test\",\"stages\":["
            "{\"goal\":\"Wrap\",\"actions\":[],\"checks\":[\"Wrapped\"],"
            "\"requirements\":[{\"kind\":\"mode-enabled\","
            "\"value\":\"Visual Line\"}]}]}"))))

(ert-deftest llm-test-prerequisite-stages-do-not-invent-assertions ()
  "A prerequisite-only stage retains empty checks; the plan needs real checks."
  (let* ((plan (llm-test--parse-action-plan
                (concat "{\"instructions\":\"Work\",\"stages\":["
                        "{\"goal\":\"Setup\",\"actions\":[],\"checks\":[],"
                        "\"requirements\":[{\"kind\":\"selected-buffer\","
                        "\"value\":\"work\"}]},"
                        "{\"goal\":\"Test\",\"actions\":[],\"checks\":[\"Text visible\"],"
                        "\"requirements\":[]}]}")))
         (stage (car (plist-get plan :stages))))
    (should-not (plist-get stage :actions))
    (should (equal (plist-get stage :requirements)
                   '((selected-buffer "work"))))))

(ert-deftest llm-test-native-command-events-credit-m-x-invocation ()
  "Credit the command selected through M-x while its own prompt is active."
  (let ((info (llm-test--start-emacs)))
    (unwind-protect
        (progn
          (llm-test--eval-in-emacs
           info
           "(progn
              (defun llm-test-native-read ()
                (interactive) (insert (read-string \"Native: \")))
              (setq llm-test--record-command-events t
                    unread-command-events
                    (append (listify-key-sequence (kbd \"M-x\"))
                            (string-to-list \"llm-test-native-read\")
                            (listify-key-sequence (kbd \"RET\")))))")
          (sleep-for 0.5)
          (let ((frame (json-parse-string
                        (llm-test--decision-frame info) :object-type 'alist)))
            (should (alist-get 'active (alist-get 'minibuffer frame)))
            (should (llm-test--prerequisite-evidence-p
                     '(command "llm-test-native-read") frame nil))))
      (llm-test--stop-emacs info))))

(ert-deftest llm-test-prerequisite-attribution-keeps-routes-optional ()
  "Ground keys literally and native methods in original source lines."
  (let ((setup "Enable fido-mode.")
        (test "Use C-x b and RET. Select the generated buffer using its menu."))
    (should-not (llm-test--prerequisite-source-error
                 '(mode-enabled "fido-mode" ("setup-1")) setup test))
    (should-not (llm-test--prerequisite-source-error
                 '(key "C-x b" ("test-1")) setup test))
    (should (llm-test--prerequisite-source-error
             '(key "g" ("test-1")) setup test))
    (should-not (llm-test--prerequisite-source-error
             '(command "buffer-menu-open"
                       ("test-1")) setup test))
    (should-not (llm-test--prerequisite-source-error
                 '(observed "A native menu selection was performed"
                            ("test-1")) setup test))
    (should-not (llm-test--prerequisite-source-error
                 '(selected-buffer "*Buffer List*" ("test-1")) setup test
                 "The menu is displayed in *Buffer List*."))
    (should (llm-test--prerequisite-source-error
             '(command "buffer-menu-open" ("feedback-1"))
             setup test))))

(ert-deftest llm-test-buffer-pattern-prerequisites-ground-runtime-identities ()
  "Pattern contracts use named source literals and actual selected frame names."
  (let ((text "Select the buffer starting with exploration- and ending with -target.")
        (frame '((selected-window (buffer . "exploration-abcd-target"))
                 (minibuffer (active)))))
    (dolist (requirement '((selected-buffer-prefix "exploration-" ("test-1"))
                           (selected-buffer-suffix "-target" ("test-1"))))
      (should-not (llm-test--prerequisite-source-error requirement "" text))
      (should (llm-test--prerequisite-evidence-p requirement frame nil)))
    (should (llm-test--prerequisite-source-error
             '(selected-buffer "request-input" ("test-1")) "" text))
    (should-not (llm-test--prerequisite-evidence-p
                 '(selected-buffer-suffix "-other") frame nil))))

(ert-deftest llm-test-literal-input-requires-an-editor-or-search-channel ()
  "Read-only interfaces offer commands, while active search accepts text."
  (let ((frame '((selected-window (number . 0))
                 (windows . [((number . 0) (read-only . t))]))))
    (should-not (llm-test--free-action-applicable-p
                 '(buffer-input "name" "Type" nil "buffer") frame))
    (should (llm-test--free-action-applicable-p
             '(key "C-n" "Navigate" nil "buffer") frame))
    (setf (alist-get 'isearch-active frame) t)
    (should (llm-test--free-action-applicable-p
             '(buffer-input "name" "Search" nil "buffer") frame))))

(ert-deftest llm-test-free-catalog-exposes-required-mode-capability ()
  "A native mode requirement remains actionable without a scripted mode step."
  (cl-letf (((symbol-function 'llm-test--decision-key-actions) (lambda (_) nil)))
    (let ((catalog (llm-test--free-action-catalog
                    nil '(:requirements ((mode-enabled "text-mode" ("setup-1"))))
                    nil nil)))
      (should (seq-some (lambda (a) (equal (seq-take a 2) '(command text-mode)))
                        catalog)))))

(ert-deftest llm-test-progress-review-cannot-bypass-facts-or-assertions ()
  "A tool-free review can acknowledge only the current observed requirement."
  (cl-letf (((symbol-function 'llm-capabilities) (lambda (_) '(json-response)))
            ((symbol-function 'llm-test--planning-reference) (lambda (&rest _) nil))
            ((symbol-function 'llm-test--decision-key-actions) (lambda (_) nil))
            ((symbol-function 'llm-chat-async)
             (lambda (_ prompt success _)
               (should-not (llm-chat-prompt-tools prompt))
               (funcall success
                        "{\"status\":\"complete-prerequisite\",\"evidence\":\"Typing and confirmation are recorded; the prompt closed.\",\"actions\":[]}"))))
    (should (eq (plist-get
                 (llm-test--review-decision-progress
                  nil nil "History" '(observed "Reply confirmed")) :status)
                'complete-prerequisite))
    (dolist (pending '(nil (selected-buffer "work") (command "text-mode")))
      (should (eq (plist-get (llm-test--review-decision-progress
                             nil nil "History" pending) :status)
                  'reconsider)))))

(ert-deftest llm-test-progress-review-rejects-elisp-recovery ()
  "The additional chat path cannot supply an evaluation operation."
  (cl-letf (((symbol-function 'llm-capabilities) (lambda (_) '(json-response)))
            ((symbol-function 'llm-test--planning-reference)
             (lambda (&rest _) '(:commands ("eval-expression"))))
            ((symbol-function 'llm-test--decision-key-actions) (lambda (_) nil))
            ((symbol-function 'llm-chat-async)
             (lambda (_ prompt success _)
               (should-not (llm-chat-prompt-tools prompt))
               (funcall success
                        "{\"status\":\"recover\",\"evidence\":\"Fix\",\"actions\":[{\"kind\":\"command\",\"value\":\"eval-expression\",\"description\":\"Eval\",\"context\":\"buffer\"}]}"))))
    (should-error (llm-test--review-decision-progress
                   nil nil "History" '(observed "Work done")))))

(ert-deftest llm-test-free-planner-schema-requires-source-line-enum ()
  "The provider schema must permit and require the locally validated source."
  (let ((llm-test-free-decision-actions t))
    (cl-letf (((symbol-function 'llm-capabilities) (lambda (_) '(json-response)))
              ((symbol-function 'llm-test--planning-reference) (lambda (&rest _) nil))
              ((symbol-function 'llm-chat-async)
               (lambda (_ prompt success _)
                 (let* ((schema (llm-chat-prompt-response-format prompt))
                        (stage (plist-get (plist-get (plist-get schema :properties)
                                                    :stages) :items))
                        (item (plist-get (plist-get (plist-get stage :properties)
                                                   :requirements) :items)))
                   (should (plist-get (plist-get item :properties) :source))
                   (should (member "source" (append (plist-get item :required) nil)))
                   (let ((source (plist-get (plist-get item :properties) :source)))
                     (should (equal (plist-get (plist-get source :items) :enum)
                                    ["setup-1" "test-1"]))))
                 (funcall success
                          (concat "{\"instructions\":\"Test\",\"stages\":["
                                  "{\"goal\":\"Configured\",\"requirements\":["
                                  "{\"kind\":\"mode-enabled\",\"value\":\"text-mode\","
                                  "\"source\":[\"setup-1\"]}],\"actions\":["
                                  "{\"kind\":\"command\",\"value\":\"text-mode\","
                                  "\"description\":\"Mode\",\"optional\":false,"
                                  "\"context\":\"buffer\"}],\"checks\":[\"Text visible\"]}]}")))))
      (should (llm-test--plan-decision-actions nil "Enable text-mode." "Check text")))))

(ert-deftest llm-test-assertion-sources-retain-temporal-boundaries ()
  "A later explicit confirmation cannot lock an earlier prompt assertion."
  (let* ((plan (llm-test--parse-action-plan
                "{\"instructions\":\"Inspect phases\",\"stages\":[{\"goal\":\"Switch\",\"requirements\":[],\"actions\":[],\"checks\":[{\"text\":\"Prompt appeared\",\"source\":[\"test-2\"]},{\"text\":\"Prompt closed\",\"source\":[\"test-4\"]}]}]}"))
         (checks (plist-get (car (plist-get plan :stages)) :actions))
         (opening '(key "C-x b" ("test-1")))
         (confirmation '(key "RET" ("test-3"))))
    (should (equal (nth 5 (car checks)) '("test-2")))
    (should (llm-test--operation-before-check-p opening (car checks)))
    (should-not (llm-test--operation-before-check-p confirmation (car checks)))
    (should (llm-test--operation-before-check-p confirmation (cadr checks)))))

(ert-deftest llm-test-confirmation-waits-for-appropriate-input ()
  "A proposed RET cannot commit an unfinished prompt."
  (let ((typed nil) (closed nil) (calls 0))
    (cl-letf (((symbol-function 'llm-test--eval-in-emacs) (lambda (&rest _) nil))
              ((symbol-function 'llm-test--decision-key-actions) (lambda (_) nil))
              ((symbol-function 'sit-for) (lambda (&rest _) nil))
              ((symbol-function 'llm-test--decision-frame)
               (lambda (_)
                 (if closed "{}"
                   "{\"minibuffer\":{\"active\":true}}")))
              ((symbol-function 'llm-test--decision-act)
               (lambda (_ a)
                 (if (eq (car a) 'key)
                     (progn (should typed) (setq closed t))
                   (setq typed t))
                 "done"))
              ((symbol-function 'llm-decide)
               (lambda (_ questions _)
                 (cl-incf calls)
                 (if (= calls 2)
                     (progn
                       (should (= (length questions) 1))
                       (should-not (assq 'a1 (llm-question-choice-choices
                                             (car questions))))
                       (list (cons 'action (make-llm-decision-choice
                                            :choice 'a0 :confidence 0.95))))
                   (list (cons 'confirmation (make-llm-decision-bool
                                             :confidence (if typed 0.95 0.05)))
                         (cons 'work (make-llm-decision-bool :confidence 0.95))
                         (cons 'verdict (make-llm-decision-choice
                                        :choice 'verify :confidence 0.95))
                         (cons 'action (make-llm-decision-choice
                                       :choice 'a1 :confidence 0.95)))))))
      (should
       (llm-test-result-passed-p
        (llm-test--run-free-decision-test
         nil nil "" "Enter Title, then press RET. Verify completion."
         '(:instructions "Finish prompt"
           :stages ((:goal "Entered"
                     :requirements ((key "RET" ("test-1")))
                     :actions ((minibuffer-input "Title" "Title" nil "minibuffer")
                               (key "RET" "Confirm" nil "minibuffer")
                               (verify "Complete" "Check" nil))))))))
      (should typed)
      (should closed)
      (should (= calls 4)))))

(ert-deftest llm-test-advice-does-not-lock-an-original-assertion ()
  "A wrong generated input channel cannot block an already satisfied test."
  (cl-letf (((symbol-function 'llm-test--eval-in-emacs) (lambda (&rest _) nil))
            ((symbol-function 'llm-test--decision-frame)
             (lambda (_) "{\"selected-window\":{\"buffer\":\"work\"}}"))
            ((symbol-function 'llm-test--decision-key-actions) (lambda (_) nil))
            ((symbol-function 'llm-decide)
             (lambda (_ questions context)
               (should (= (length questions) 5))
               (should (string-match-p "Planner advice (revisable" context))
               (should-not (string-match-p "assertion (LOCKED" context))
               (list (cons 'work (make-llm-decision-bool :confidence 0.95))
                       (cons 'verdict (make-llm-decision-choice
                                    :choice 'verify :confidence 0.99))))))
    (should (llm-test-result-passed-p
             (llm-test--run-free-decision-test
              nil nil "The work buffer is already selected." "Check work is selected."
              '(:instructions "Inspect"
                :stages ((:goal "Selected"
                          :requirements ((buffer-input "guessed" ("test-1")))
                          :actions ((verify "Work selected" "Check" nil))))))))))

(ert-deftest llm-test-explicit-operations-and-derived-routes-differ ()
  "Only source-named invocations have hard evidence contracts."
  (let ((text "Use C-x b. Run list-buffers. Enter the observed token and confirm."))
    (should (llm-test--mandatory-operation-p
             '(key "C-x b" ("test-1")) "" text))
    (should (llm-test--mandatory-operation-p
             '(command "list-buffers" ("test-1")) "" text))
    (dolist (r '((key "RET" ("test-1"))
                 (command "switch-to-buffer" ("test-1"))
                 (buffer-input "token" ("test-1"))
                 (selected-buffer "*Buffer List*" ("test-1"))))
      (should-not (llm-test--mandatory-operation-p r "" text)))))

(ert-deftest llm-test-free-prerequisites-lock-assertions-and-survive-skip ()
  "A premature model verdict cannot bypass evidence, even after a route skip."
  (let ((calls 0) (selected nil))
    (cl-letf (((symbol-function 'llm-test--eval-in-emacs)
               (lambda (&rest _) nil))
              ((symbol-function 'llm-test--decision-frame)
               (lambda (_)
                 (if selected
                     "{\"selected-window\":{\"buffer\":\"work\"}}" "{}")))
              ((symbol-function 'llm-test--decision-key-actions) (lambda (_) nil))
              ((symbol-function 'sit-for) (lambda (&rest _) nil))
              ((symbol-function 'llm-test--decision-act)
               (lambda (_ _) (setq selected t) "done"))
              ((symbol-function 'llm-decide)
               (lambda (_ questions context)
                 (cl-incf calls)
                 (if (< calls 3)
                     (progn
                       (should (= (length questions) 1))
                       (should (string-match-p "assertion (LOCKED" context)))
                   (should (= (length questions) 5)))
                 ;; Deliberately return an unoffered verdict.  It must be ignored.
                 (list (cons 'work (make-llm-decision-bool :confidence 0.95))
                       (cons 'verdict
                             (make-llm-decision-choice
                              :choice 'verify :confidence 0.99))
                       (cons 'action
                             (make-llm-decision-choice
                              :choice (if (= calls 1) 'skip 'a0)
                              :confidence 0.95))))))
      (should (llm-test-result-passed-p
               (llm-test--run-free-decision-test
                nil nil "" "Press C-x b. Check work selected."
                '(:instructions "Select work"
                  :stages ((:goal "Selected"
                            :requirements ((key "C-x b" ("test-1")))
                            :actions ((key "C-x b" "Select" nil "buffer")
                                      (verify "Work selected" "Check" nil))))))))
      (should selected)
      (should (= calls 3)))))

(ert-deftest llm-test-free-skip-advances-guidance-without-executing ()
  "Skipping navigation leaves the assertion pending and inputs available."
  (let ((executed nil) (calls 0))
    (cl-letf (((symbol-function 'llm-test--eval-in-emacs)
               (lambda (&rest _) nil))
              ((symbol-function 'llm-test--decision-frame) (lambda (_) "{}"))
              ((symbol-function 'llm-test--decision-key-actions) (lambda (_) nil))
              ((symbol-function 'sit-for) (lambda (&rest _) nil))
              ((symbol-function 'llm-test--decision-act)
               (lambda (_ action) (push (cadr action) executed) "typed"))
              ((symbol-function 'llm-decide)
               (lambda (_ questions context)
                 (cl-incf calls)
                 (when (= calls 2)
                   (should-not executed)
                   (should (string-match-p
                            "NEXT SUGGESTED operation.*(buffer-input" context))
                   (should (assq 'a0
                                 (llm-question-choice-choices
                                  (car (last questions))))))
                 (list (cons 'work (make-llm-decision-bool :confidence 0.95))
                       (cons 'verdict
                             (make-llm-decision-choice
                              :choice (if (= calls 3) 'verify 'continue)
                              :confidence 0.95))
                       (cons 'action
                             (make-llm-decision-choice
                              :choice (if (= calls 1) 'skip 'a1)
                              :confidence 0.95))))))
      (should (llm-test-result-passed-p
               (llm-test--run-free-decision-test
                nil nil "" ""
                '(:instructions "Already at the beginning; enter text"
                  :stages ((:goal "Text entered"
                            :actions
                            ((command beginning-of-buffer "Anchor" nil "buffer")
                             (buffer-input "wanted" "Type" nil "buffer")
                             (verify "Wanted visible" "Check" nil))))))))
      (should (equal executed '("wanted")))
      (should (= calls 3)))))

(ert-deftest llm-test-catalog-extension-rejects-elisp-and-assertions ()
  "Chat catalog responses cannot add evaluation or modify verification goals."
  (dolist (item '((:kind "command" :value "eval-expression"
                         :description "Eval" :context "buffer")
                 (:kind "verify" :value "Changed assertion"
                        :description "Change" :context "buffer")
                 (:kind "buffer-input" :value "text"
                        :description "Missing context")))
    (cl-letf (((symbol-function 'llm-capabilities)
               (lambda (_) '(json-response)))
              ((symbol-function 'llm-chat-async)
               (lambda (_ _ success _)
                 (funcall success (json-serialize `(:actions ,(vector item))))))
              ((symbol-function 'llm-test--planning-reference)
               (lambda (&rest _) '(:commands ("eval-expression"))))
              ((symbol-function 'llm-test--decision-key-actions)
               (lambda (_) nil)))
      (should-error (llm-test--extend-decision-catalog nil nil "")))))

(ert-deftest llm-test-free-plan-declares-unknown-input ()
  "A runtime input declaration is preserved but is never executable."
  (let* ((llm-test-free-decision-actions t)
         (plan (llm-test--parse-action-plan
                "{\"instructions\":\"Discover token\",\"stages\":[{\"goal\":\"Accepted\",\"actions\":[{\"kind\":\"request-input\",\"value\":\"Visible token\",\"description\":\"Enter token\",\"context\":\"minibuffer\",\"optional\":false}],\"checks\":[\"Accepted\"]}]}"))
         (action (car (plist-get (car (plist-get plan :stages)) :actions))))
    (should (eq (car action) 'request-input))
    (should-not (llm-test--free-action-applicable-p
                 action '((minibuffer . ((active . t))))))))

(ert-deftest llm-test-catalog-extension-retains-valid-proposals ()
  "An invented command does not discard a valid runtime input proposal."
  (cl-letf (((symbol-function 'llm-capabilities)
             (lambda (_) '(json-response)))
            ((symbol-function 'llm-test--planning-reference)
             (lambda (&rest _) '(:commands ("next-line"))))
            ((symbol-function 'llm-test--decision-key-actions)
             (lambda (_) nil))
            ((symbol-function 'llm-chat-async)
             (lambda (_ prompt success _)
               (should-not (llm-chat-prompt-tools prompt))
               (funcall success
                        "{\"actions\":[{\"kind\":\"command\",\"value\":\"invented\",\"description\":\"Bad\",\"context\":\"buffer\"},{\"kind\":\"minibuffer-input\",\"value\":\"runtime-token\",\"description\":\"Enter observed token\",\"context\":\"minibuffer\"}]}"))))
    (should (equal (llm-test--extend-decision-catalog nil nil "")
                   '((minibuffer-input "runtime-token"
                                       "Enter observed token" nil "minibuffer"))))))

(ert-deftest llm-test-free-agent-resumes-after-catalog-expansion ()
  "Missing runtime input is requested as choices and then executed by decisions."
  (let ((typed nil) (calls 0) (requests 0))
    (cl-letf (((symbol-function 'llm-test--eval-in-emacs)
               (lambda (&rest _) nil))
              ((symbol-function 'llm-test--decision-frame)
               (lambda (_) (if typed "{\"message\":\"entered\"}" "{}")))
              ((symbol-function 'llm-test--decision-key-actions)
               (lambda (_) nil))
              ((symbol-function 'llm-test--planner-provider)
               (lambda (&optional _) 'planner))
              ((symbol-function 'llm-test--extend-decision-catalog)
               (lambda (provider _ _)
                 (should (eq provider 'planner))
                 (cl-incf requests)
                 '((buffer-input "observed-value" "Copy visible value" nil "buffer"))))
              ((symbol-function 'llm-test--decision-act)
               (lambda (_ a) (setq typed (cadr a)) "typed"))
              ((symbol-function 'sit-for) (lambda (&rest _) nil))
              ((symbol-function 'llm-decide)
               (lambda (_ questions _)
                 (cl-incf calls)
                 (when (= calls 2)
                   (should (string-match-p
                            "EXACT literal \"observed-value\""
                            (cdar (llm-question-choice-choices (car (last questions)))))))
                 (list (cons 'work (make-llm-decision-bool :confidence 0.95))
                       (cons 'verdict
                             (make-llm-decision-choice
                              :choice (if typed 'verify 'continue) :confidence 0.95))
                       (cons 'action
                             (make-llm-decision-choice
                              :choice (if (= calls 1) 'extend 'a0)
                              :confidence 0.05))))))
      (should (llm-test-result-passed-p
               (llm-test--run-free-decision-test
                nil nil "" ""
                '(:instructions "Copy a visible runtime value"
                  :stages ((:goal "Copied"
                            :actions ((request-input "Visible value" "Discover" nil "buffer")
                                      (verify "Copied" "Check" nil))))))))
      (should (equal typed "observed-value"))
      (should (= requests 1))
      (should (= calls 3)))))

(ert-deftest llm-test-free-run-retains-explicit-planner-provider ()
  "Runtime catalog requests retain the provider passed to the test runner."
  (let ((llm-test-plan-decision-actions t)
        (llm-test-free-decision-actions t)
        (llm-test-planner-provider nil)
        (process-environment (copy-sequence process-environment)))
    (setenv "LLM_TEST_PLANNER_PROVIDER_ELISP" nil)
    (cl-letf (((symbol-function 'llm-test--resolve-debug) (lambda () nil))
              ((symbol-function 'llm-test--decision-provider) (lambda () 'decision))
              ((symbol-function 'llm-test--plan-decision-actions)
               (lambda (provider &rest _)
                 (should (eq provider 'explicit))
                 '(:instructions "Test" :stages nil)))
              ((symbol-function 'llm-test--audit-action-plan) (lambda (&rest _) nil))
              ((symbol-function 'llm-test--run-decision-test)
               (lambda (&rest _)
                 (should (eq (llm-test--planner-provider) 'explicit))
                 (make-llm-test-result :passed-p t :reason "done"))))
      (should (llm-test-result-passed-p
               (llm-test--run-test 'explicit nil ""
                                   (make-llm-test-spec :description "Test")))))))

(ert-deftest llm-test-free-work-and-assertions-share-one-request ()
  "Original work gates assertions in the same request, before any pass or fail."
  (let ((executed nil))
    (cl-letf (((symbol-function 'llm-test--eval-in-emacs)
               (lambda (&rest _) nil))
              ((symbol-function 'llm-test--decision-frame) (lambda (_) "{}"))
              ((symbol-function 'llm-test--decision-key-actions) (lambda (_) nil))
              ((symbol-function 'sit-for) (lambda (&rest _) nil))
              ((symbol-function 'llm-test--decision-act)
               (lambda (_ action) (setq executed (cadr action)) "done"))
              ((symbol-function 'llm-decide)
               (lambda (_ questions _)
                 (should (= (length questions) 5))
                 (should (llm-question-bool-p (car questions)))
                 (should (seq-every-p #'llm-question-bool-p (seq-take questions 3)))
                 (should (seq-every-p #'llm-question-choice-p (seq-drop questions 3)))
                 (list (cons 'work (make-llm-decision-bool :confidence (if executed 0.95 0.05)))
                       (cons 'verdict
                             (make-llm-decision-choice
                              :choice 'verify
                              :confidence 0.95))
                       (cons 'action
                             (make-llm-decision-choice :choice 'a0 :confidence 0.95))))))
      (should (llm-test-result-passed-p
               (llm-test--run-free-decision-test
                nil nil "" ""
                '(:instructions "Run mode even if text is already visible"
                  :stages ((:goal "Configured"
                            :actions ((command text-mode "Required setup" nil "buffer")
                                      (verify "Text visible" "Check" nil))))))))
      (should (eq executed 'text-mode)))))

(ert-deftest llm-test-controller-results-ignore-ambient-print-limits ()
  "UI print settings must not truncate data crossing the controller boundary."
  (let ((file (make-temp-file "llm-test-print-result-"))
        (print-level 1) (print-length 1))
    (unwind-protect
        (progn
          (eval (read (llm-test--wrap-eval-with-tempfile
                       "'((one two three) (four five six))" file)) t)
          (should (equal (read (llm-test--read-eval-tempfile file))
                         '((one two three) (four five six)))))
      (delete-file file))))

(ert-deftest llm-test-native-catalog-uses-selected-ui-buffer ()
  "Bindings come from the selected Org buffer and then the active minibuffer."
  (let ((info (llm-test--start-emacs)))
    (unwind-protect
        (progn
          (llm-test--eval-in-emacs
           info "(progn (switch-to-buffer \"native-catalog\") (org-mode))")
          (let ((bindings (llm-test--decision-key-actions info)))
            (should (equal (cdr (assoc "RET" bindings)) "org-return"))
            (should (seq-some (lambda (b) (equal (cdr b) "org-todo")) bindings))
            (should (assoc "C-x C-b" bindings))
            (should (assoc "C-h m" bindings)))
          (llm-test--eval-in-emacs
           info "(run-at-time 0 nil (lambda () (read-string \"Value: \")))")
          (sit-for 0.1)
          (let ((bindings (llm-test--decision-key-actions info)))
            (should (equal (cdr (assoc "RET" bindings)) "exit-minibuffer"))
            (should-not (seq-some (lambda (b) (equal (cdr b) "org-todo")) bindings))))
      (llm-test--stop-emacs info))))

(ert-deftest llm-test-visible-window-focus-is-contextual ()
  "Focus choices name visible targets and disappear during prompt input."
  (let ((frame '((selected-window (number . 0) (buffer . "body"))
                 (windows . [((number . 0) (buffer . "body"))
                             ((number . 1) (buffer . "*Menu*"))]))))
    (cl-letf (((symbol-function 'llm-test--decision-key-actions)
               (lambda (_) nil)))
      (let ((catalog (seq-filter
                      (lambda (a) (eq (car a) 'focus-window))
                      (llm-test--free-action-catalog nil nil nil frame))))
        (should (= (length catalog) 1))
        (should (equal (seq-take (car catalog) 2) '(focus-window 1)))
        (should (string-match-p "\\*Menu\\*"
                                (llm-test--free-action-label (car catalog) frame))))
      (setf (alist-get 'minibuffer frame) '((active . t)))
      (should-not (llm-test--free-action-catalog nil nil nil frame)))))

(ert-deftest llm-test-selection-uses-its-active-controls ()
  "A widget's active map scopes movement and disallows pasted body text."
  (let ((frame '((selection-active . t)
                 (selection-controls (n . "widget-next")
                                     (RET . "widget-confirm"))
                 (selected-window (number . 0) (buffer . "widget")))))
    (should (llm-test--free-action-applicable-p
             '(key "n" "Move selection" nil "buffer") frame))
    (should-not (llm-test--free-action-applicable-p
                 '(key "C-n" "Guessed selection movement" nil "buffer") frame))
    (should-not (llm-test--free-action-applicable-p
                 '(buffer-input "Title" "Paste" nil "buffer") frame))
    (should (llm-test--free-action-applicable-p
             '(key "C-g" "Cancel" nil "buffer") frame))))

(ert-deftest llm-test-history-bounds-snapshots-preserves-events ()
  "Older visual snapshots may be omitted, while action and phase proof remains."
  (let* ((history (append
                   (cl-loop for i from 12 downto 1
                            collect (format "Milestone %d observed visible state: old" i))
                   '("Action (key RET) => done"
                     "UI input/status transition: prompt closed"
                     "Verify original assertion")))
         (context (llm-test--free-history-context history)))
    (should (= 8 (length (seq-filter
                         (lambda (line) (string-prefix-p "Milestone " line))
                         (split-string context "\n")))))
    (should (string-match-p "Action (key RET)" context))
    (should (string-match-p "prompt closed" context))
    (should (string-match-p "Verify original assertion" context))))

(ert-deftest llm-test-wait-observes-without-reissuing-a-command ()
  "A bounded wait preserves async progress and stays out of input phases."
  (let ((waited nil))
    (cl-letf (((symbol-function 'sit-for)
               (lambda (seconds) (setq waited seconds))))
      (should (stringp (llm-test--decision-act nil '(wait 3))))
      (should (= waited 3))
      (should-error (llm-test--decision-act nil '(wait 120))))
    (should (llm-test--free-action-applicable-p '(wait 3) nil))
    (dolist (frame '(((minibuffer (active . t)))
                     ((selection-active . t))
                     ((input-request . t))
                     ((isearch-active . t))))
      (should-not (llm-test--free-action-applicable-p '(wait 3) frame)))
    (should (string-match-p
             "Agent Running"
             (prin1-to-string
              (llm-test--free-observation
               '((windows ((header-line . "Agent Running"))))))))))

(ert-deftest llm-test-history-bounds-large-frames-preserves-action-evidence ()
  "A few huge visible frames cannot exhaust the context's history allocation."
  (let* ((llm-test-free-history-snapshot-budget 150)
         (history
          (list "Milestone 2 observed visible state: current"
                (concat "Milestone 1 observed visible state: " (make-string 200 ?x))
                "Action (key RET): title accepted"
                "Verify original assertion"))
         (context (llm-test--free-history-context history)))
    (should (string-match-p "current" context))
    (should-not (string-match-p "xxxxxxxx" context))
    (should (string-match-p "title accepted" context))
    (should (string-match-p "Verify original assertion" context))))

(ert-deftest llm-test-evidence-verdict-requires-support-without-contradiction ()
  "Unknown, conflicting and missing evidence cannot produce a verdict."
  (let ((yes (make-llm-decision-bool :confidence 0.95))
        (no (make-llm-decision-bool :confidence 0.05))
        (unknown (make-llm-decision-bool :confidence 0.5)))
    (should (eq 'verify (llm-decision-choice-choice
                        (llm-test--free-evidence-verdict yes no))))
    (should (eq 'fail (llm-decision-choice-choice
                      (llm-test--free-evidence-verdict no yes))))
    (should-not (llm-test--free-evidence-verdict yes yes))
    (should-not (llm-test--free-evidence-verdict no no))
    (should-not (llm-test--free-evidence-verdict unknown no))
    (should-not (llm-test--free-evidence-verdict yes nil))))

(ert-deftest llm-test-planned-waits-repeat-without-reissuing-work ()
  "An unchanged async frame may be observed repeatedly with a planned wait."
  (let ((waits 0) (llm-test-decision-max-actions 5))
    (cl-letf (((symbol-function 'llm-test--eval-in-emacs) (lambda (&rest _) nil))
              ((symbol-function 'llm-test--decision-key-actions) (lambda (_) nil))
              ((symbol-function 'llm-test--decision-frame) (lambda (_) "{}"))
              ((symbol-function 'sit-for) (lambda (&rest _) nil))
              ((symbol-function 'llm-test--decision-act)
               (lambda (_ action)
                 (should (equal (seq-take action 2) '(wait 3)))
                 (cl-incf waits) "Waited"))
              ((symbol-function 'llm-decide)
               (lambda (_ questions _)
                 (when (< waits 3)
                   (should (assq 'a0 (llm-question-choice-choices
                                     (car (last questions))))))
                 (list
                  (cons 'work (make-llm-decision-bool
                               :confidence (if (= waits 3) 0.95 0.05)))
                  (cons 'supported (make-llm-decision-bool :confidence 0.95))
                  (cons 'contradicted (make-llm-decision-bool :confidence 0.05))
                  (cons 'action (make-llm-decision-choice
                                 :choice 'a0 :confidence 0.95))))))
      (should (llm-test-result-passed-p
               (llm-test--run-free-decision-test
                nil nil "" "Wait for the job. Verify completion."
                '(:instructions "Observe job"
                  :stages ((:goal "Completed job" :requirements nil
                            :actions ((wait 3 "Observe" nil "buffer")
                                      (verify "Complete" "Check" nil)))))))))
    (should (= waits 3))))

(ert-deftest llm-test-action-check-defers-an-edit-until-navigation ()
  "A rejected edit changes no UI and is offered again after its target changes."
  (let ((llm-test-free-check-actions t) (llm-test-decision-max-actions 5)
        (first nil) (edited nil) (checks 0))
    (cl-letf (((symbol-function 'llm-test--eval-in-emacs) (lambda (&rest _) nil))
              ((symbol-function 'llm-test--decision-key-actions) (lambda (_) nil))
              ((symbol-function 'sit-for) (lambda (&rest _) nil))
              ((symbol-function 'llm-test--decision-frame)
               (lambda (_)
                 (format "{\"selected-window\":{\"number\":0},\"windows\":[{\"number\":0,\"point-line-text\":%S}]}"
                         (if first "First" "Second"))))
              ((symbol-function 'llm-test--decision-act)
               (lambda (_ action)
                 (if (eq (car action) 'key) (setq first t)
                   (should first) (setq edited t)) "Done"))
              ((symbol-function 'llm-decide)
               (lambda (_ questions _)
                 (if (eq (llm-question-name (car questions)) 'appropriate)
                     (progn
                       (cl-incf checks)
                       (list (cons 'appropriate
                                   (make-llm-decision-bool
                                    :confidence (if (= checks 1) 0.05 0.95)))))
                   (list
                    (cons 'work (make-llm-decision-bool
                                 :confidence (if edited 0.95 0.05)))
                    (cons 'supported (make-llm-decision-bool :confidence 0.95))
                    (cons 'contradicted (make-llm-decision-bool :confidence 0.05))
                    (cons 'action (make-llm-decision-choice
                                   :choice 'a0 :confidence 0.95)))))))
      (should (llm-test-result-passed-p
               (llm-test--run-free-decision-test
                nil nil "" "Demote First, then verify the edit."
                '(:instructions "Edit First"
                  :stages ((:goal "First demoted" :requirements nil
                            :actions ((command org-demote-subtree "Demote First" nil "buffer")
                                      (key "C-n" "Navigate to First" nil "buffer")
                                      (verify "First demoted" "Check" nil)))))))))
    (should edited)
    (should (= checks 3))))

(ert-deftest llm-test-progress-check-does-not-block-a-later-negative-assertion ()
  "A generated input checkpoint cannot force judgment before its requested edit."
  (let* ((llm-test-free-decision-actions t) (llm-test-decision-max-actions 8)
         (typed nil) (done nil)
         (plan
          (llm-test--parse-stage-plan
           '(("instructions" . "Type, edit, judge original check")
             ("stages" .
              ((("goal" . "Type the heading") ("requirements" . nil)
                ("actions" . ((("kind" . "input") ("value" . "* TODO Item")
                                ("description" . "Type heading")
                                ("context" . "buffer"))))
                ("checks" . ((("text" . "Heading says TODO")
                               ("role" . "progress") ("source" . ("test-1"))))))
               (("goal" . "Mark DONE and judge original assertion")
                ("requirements" . nil)
                ("actions" . ((("kind" . "command") ("value" . "org-todo")
                                ("description" . "Mark the heading DONE")
                                ("context" . "buffer"))))
                ("checks" . ((("text" . "Heading still says TODO")
                               ("role" . "assertion")
                               ("source" . ("test-2"))))))))))))
    (should (eq 'progress
                (car (cadr (plist-get (car (plist-get plan :stages)) :actions)))))
    (cl-letf (((symbol-function 'llm-test--eval-in-emacs) (lambda (&rest _) nil))
              ((symbol-function 'llm-test--decision-key-actions) (lambda (_) nil))
              ((symbol-function 'sit-for) (lambda (&rest _) nil))
              ((symbol-function 'llm-test--decision-frame) (lambda (_) "{}"))
              ((symbol-function 'llm-test--decision-act)
               (lambda (_ action)
                 (if (eq (car action) 'buffer-input) (setq typed t)
                   (should typed) (setq done t)) "Done"))
              ((symbol-function 'llm-decide)
               (lambda (_ questions _)
                 (let* ((verdict (seq-find
                                  (lambda (q) (eq (llm-question-name q) 'verdict))
                                  questions))
                        (progress (assq 'complete (llm-question-choice-choices verdict))))
                   (list
                    (cons 'work (make-llm-decision-bool
                                 :confidence (if done 0.95 0.05)))
                    (cons 'supported (make-llm-decision-bool :confidence 0.05))
                    (cons 'contradicted (make-llm-decision-bool :confidence 0.95))
                    (cons 'verdict (make-llm-decision-choice
                                    :choice (if (and progress typed) 'complete 'continue)
                                    :confidence 0.95))
                    (cons 'action (make-llm-decision-choice
                                   :choice 'a0 :confidence 0.95)))))))
      (should-not
       (llm-test-result-passed-p
        (llm-test--run-free-decision-test
         nil nil "" "Type the heading, then mark it DONE.\nCheck that it still says TODO."
         plan))))
    (should typed)
    (should done)))

(ert-deftest llm-test-frame-includes-visible-line-prefixes ()
  "Display-only hierarchy indentation is visible without changing stored text."
  (let ((info (llm-test--start-emacs)))
    (unwind-protect
        (progn
          (llm-test--eval-in-emacs
           info "(progn (switch-to-buffer \"prefixes\")
                   (insert \"parent\\nchild\\n\")
                   (put-text-property 8 14 'line-prefix \"   \"))")
          (let* ((frame (json-parse-string (llm-test--decision-frame info)
                                          :object-type 'alist :array-type 'list))
                 (window (car (alist-get 'windows frame))))
            (should (member "   child\n" (append (alist-get 'lines window) nil)))
            (should (eq t (alist-get 'display-transformed window))))
          (should (equal "\"parent\\nchild\\n\""
                         (llm-test--eval-in-emacs info "(with-current-buffer \"prefixes\" (buffer-substring-no-properties (point-min) (point-max)))"))))
      (llm-test--stop-emacs info))))

(ert-deftest llm-test-focus-selects-only-the-observed-live-window ()
  "Native focus changes selection and rejects a stale target after layout change."
  (let ((info (llm-test--start-emacs)))
    (unwind-protect
        (progn
          (llm-test--eval-in-emacs
           info "(progn (switch-to-buffer \"first\")
                   (set-window-buffer (split-window-right)
                                      (get-buffer-create \"second\")))")
          (llm-test--decision-act
           info '(focus-window 1 "Select second" nil "window" "second"))
          (should (equal "\"second\"" (llm-test--eval-in-emacs
                                      info "(buffer-name (window-buffer))")))
          (llm-test--eval-in-emacs info "(delete-other-windows)")
          (should-error (llm-test--decision-act
                         info '(focus-window 1 "Stale" nil "window" "first"))))
      (llm-test--stop-emacs info))))

(ert-deftest llm-test-key-notation-canonicalizes-equivalent-events ()
  "Ordinary key names and C-m share RET; unrelated prefixes retain their meaning."
  (dolist (key '("Enter" "Return" "C-m" "RET"))
    (should (equal (llm-test--canonical-key key) "RET")))
  (should (equal (llm-test--canonical-key "M-0") "M-0")))

(ert-deftest llm-test-stage-retains-dismissed-prompt-evidence ()
  "Verification retains observed input after confirming closes the prompt."
  (let ((closed nil) (calls 0))
    (cl-letf (((symbol-function 'llm-test--eval-in-emacs)
               (lambda (&rest _) nil))
              ((symbol-function 'llm-test--decision-frame)
               (lambda (_)
                 (if closed
                     "{\"minibuffer\":{\"active\":false}}"
                   "{\"minibuffer\":{\"active\":true,\"input\":\"completed-name\"}}")))
              ((symbol-function 'llm-test--decision-act)
               (lambda (_ _) (setq closed t) "confirmed"))
              ((symbol-function 'sit-for) (lambda (&rest _) nil))
              ((symbol-function 'llm-decide)
               (lambda (_ _ context)
                 (cl-incf calls)
                 (when closed
                   (should (string-match-p
                            "after operation 0: observed minibuffer.*completed-name"
                            context))
                   (should (string-match-p
                            (regexp-quote
                             "CURRENT frame:\n{\"minibuffer\":{\"active\":false}}")
                            context)))
                 (list (cons 'action
                             (make-llm-decision-choice
                              :choice (if closed 'v0 'execute)
                              :confidence 0.95))))))
      (should
       (llm-test-result-passed-p
        (llm-test--run-decision-test
         nil nil "" ""
         '(:instructions "Confirm and inspect prior completion"
           :stages ((:goal "Completion confirmed"
                     :actions ((key "RET" "Confirm" nil "minibuffer")
                               (verify "Input was completed" "Check" nil))))))))
      (should (= calls 2)))))

(ert-deftest llm-test-stage-verification-choices-are-exclusive ()
  "Simultaneously true assertions must not compete for selection confidence."
  (let ((calls 0))
    (cl-letf (((symbol-function 'llm-test--eval-in-emacs)
               (lambda (&rest _) "\"{}\""))
              ((symbol-function 'llm-decide)
               (lambda (_ questions _context)
                 (let* ((choices (llm-question-choice-choices (car questions)))
                        (name (intern (format "v%d" calls))))
                   (should (= (length choices) 3))
                   (should (assq name choices))
                   (cl-incf calls)
                   (list (cons 'action (make-llm-decision-choice
                                        :choice name :confidence 0.95)))))))
      (should (llm-test-result-passed-p
               (llm-test--run-decision-test
                nil nil "" ""
                '(:instructions "Verify both"
                  :stages ((:goal "Both facts"
                            :actions ((verify "A" "Check A" nil)
                                      (verify "B" "Check B" nil))))))))
      (should (= calls 2)))))

(ert-deftest llm-test-stage-skips-absent-prompt-responses ()
  "A conditional confirmation cannot become a newline in the main buffer."
  (let ((calls 0))
    (cl-letf (((symbol-function 'llm-test--eval-in-emacs)
               (lambda (&rest _) "\"{\\\"minibuffer\\\":{\\\"active\\\":false}}\""))
              ((symbol-function 'llm-test--decision-act)
               (lambda (&rest _) (ert-fail "Executed an absent prompt reply")))
              ((symbol-function 'llm-decide)
               (lambda (_ questions _context)
                 (cl-incf calls)
                 (when (= calls 1)
                   (should-not
                    (assq 'execute (llm-question-choice-choices
                                    (car questions)))))
                 (list (cons 'action (make-llm-decision-choice
                                      :choice (if (= calls 1) 'skip 'v0)
                                      :confidence 0.95))))))
      (should
       (llm-test-result-passed-p
        (llm-test--run-decision-test
         nil nil "" ""
         '(:instructions "Confirm if prompted"
           :stages ((:goal "Action complete"
                     :actions ((key "RET" "Confirm" t "minibuffer")
                               (verify "Action complete" "Check" nil nil)))))))))))

(ert-deftest llm-test-stage-unavailable-evidence-hands-off ()
  "Unavailable evidence must not become an observed contradiction."
  (cl-letf (((symbol-function 'llm-test--eval-in-emacs)
             (lambda (&rest _) "\"{}\""))
            ((symbol-function 'llm-decide)
             (lambda (&rest _)
               (list (cons 'action (make-llm-decision-choice
                                    :choice 'unobserved :confidence 0.95))))))
	   (should-not
	    (llm-test--run-decision-test
	     nil nil "" "" '(:instructions "Inspect"
					   :stages ((:goal "Inspect"
							   :actions ((verify "Hidden fact" "Check" nil)))))))))

(ert-deftest llm-test-planner-rejects-omitted-setup-mode ()
  "Mentioning a different mode must not satisfy an explicit setup requirement."
  (cl-letf (((symbol-function 'llm-capabilities)
             (lambda (_) '(json-response)))
            ((symbol-function 'llm-chat-async)
             (lambda (_provider _prompt success _error)
               (funcall success
                        "{\"instructions\":\"Enable mode\",\"stages\":[{\"goal\":\"Mode active\",\"actions\":[{\"kind\":\"command\",\"value\":\"fido-mode\",\"description\":\"Enable Fido\",\"optional\":false}],\"checks\":[\"Fido active\"]}]}")
               nil)))
    (should-error (llm-test--plan-decision-actions nil "Enable ido-mode" ""))))

(ert-deftest llm-test-action-plan-requires-schema-capability ()
  "Do not silently omit the schema for a provider without support."
  (cl-letf (((symbol-function 'llm-capabilities) (lambda (_) nil)))
    (should-error (llm-test--plan-decision-actions nil "setup" "test"))))

(ert-deftest llm-test-action-plan-rejects-invalid-actions ()
  "Reject Elisp, malformed commands, and plans without assertions."
  (dolist (action '((:kind "eval" :value "(erase-buffer)" :description "Erase")
                    (:kind "command" :value "foo) (bar" :description "Bad")
                    (:kind "command" :value "eval-expression" :description "Eval")
                    (:kind "text" :value "hello" :description "Old input")))
    (should-error
     (llm-test--parse-action-plan
      (json-serialize
       `(:instructions "Do the test" :actions
                       ,(vector action '(:kind "verify" :value "done"
                                         :description "Verify")))))))
  (should-error
   (llm-test--parse-action-plan
    "{\"instructions\":\"Type\",\"actions\":[{\"kind\":\"buffer-input\",\"value\":\"x\",\"description\":\"Type\"}]}")))

(ert-deftest llm-test-plan-verifies-all-assertions-with-history ()
  "Each assertion is judged separately and later decisions see the history."
  (let* ((plan '(:instructions "Type then verify both facts"
                 :actions ((buffer-input "abc" "Type abc")
                           (verify "Text visible" "Check text")
                           (verify "No newline" "Check newline"))))
         (answers (list (make-llm-decision-choice :choice 'a0 :confidence 0.9)
                        (make-llm-decision-choice :choice 'a1 :confidence 0.9)
                        (make-llm-decision-bool :confidence 0.95)
                        (make-llm-decision-choice :choice 'a1 :confidence 0.9)
                        (make-llm-decision-bool :confidence 0.95)))
         (contexts nil) (executed nil))
    (cl-letf (((symbol-function 'llm-test--eval-in-emacs)
               (lambda (&rest _) (prin1-to-string "frame")))
              ((symbol-function 'llm-test--decision-act)
               (lambda (_ action) (push action executed) "typed"))
              ((symbol-function 'llm-decide)
               (lambda (_ questions context)
                 (push context contexts)
                 (list (cons (llm-question-name (car questions))
                             (pop answers))))))
      (let ((result (llm-test--run-decision-test nil nil "setup" "test" plan)))
        (should (llm-test-result-passed-p result))
        (should (= (length executed) 1))
        (should (= (length contexts) 5))
        (should (string-match-p "Text visible.*probability 0.95" (car contexts)))
        (should (string-match-p "buffer-input" (car contexts)))))))

(ert-deftest llm-test-action-plan-accepts-single-json-fence ()
  "Accept the formatting sometimes added by chat planners."
  (let ((json "{\"instructions\":\"Check\",\"actions\":[{\"kind\":\"verify\",\"value\":\"ok\",\"description\":\"Check\"}]}"))
    (should (equal (llm-test--parse-action-plan json)
                   (llm-test--parse-action-plan
                    (concat "```json\n" json "\n```"))))
    (should-error (llm-test--parse-action-plan (concat json " trailing")))))

(ert-deftest llm-test-plan-filters-input-by-minibuffer-context ()
  "Only offer typing actions in their corresponding input context."
  (dolist (active '(nil t null))
    (let ((plan '(:instructions "Select a buffer"
                  :actions ((minibuffer-input "name" "Name")
                            (buffer-input "text" "Text")
                            (command switch-to-buffer "Switch")
                            (verify "done" "Verify")
                            (fail "wrong" "Fail")))))
      (cl-letf (((symbol-function 'llm-test--eval-in-emacs)
                 (lambda (&rest _)
                   (prin1-to-string
                    (format "{\"minibuffer\":{\"active\":%s}}"
                            (pcase active ('null "null") ('nil "false") (_ "true"))))))
                ((symbol-function 'llm-decide)
                 (lambda (_ questions _context)
                   (let ((labels (mapcar #'cdr
                                         (llm-question-choice-choices
                                          (car questions)))))
                     (should (eq (and (seq-some
                                       (lambda (label)
                                         (string-prefix-p "minibuffer-input/" label))
                                       labels) t) (eq active t)))
                     (should (eq (and (seq-some
                                       (lambda (label)
                                         (string-prefix-p "buffer-input/" label))
                                       labels) t) (not (eq active t)))))
                   nil)))
        (should-not (llm-test--run-decision-test nil nil "" "" plan))))))

(ert-deftest llm-test-action-plan-expands-command-input-and-deduplicates ()
  "Normalize command arguments and avoid duplicate verification deadlocks."
  (let* ((check '(:kind "verify" :value "done" :description "Check"))
         (plan (llm-test--parse-action-plan
                (json-serialize
                 `(:instructions "Select then inspect" :actions
                   ,(vector '(:kind "switch-to-buffer" :value "test-wrap"
                              :description "Switch") check check)))))
         (actions (plist-get plan :actions)))
    (should (equal (mapcar #'car actions)
                   '(command minibuffer-input key verify)))
    (should (eq (cadar actions) 'switch-to-buffer))
    (should (equal (cadr (nth 1 actions)) "test-wrap"))))

(ert-deftest llm-test-plan-rejected-verify-informs-next-decision ()
  "A rejected Verify is recorded, suppressed, and followed by a Fail choice."
  (let ((calls 0))
    (cl-letf (((symbol-function 'llm-test--eval-in-emacs)
               (lambda (&rest _) (prin1-to-string "frame")))
              ((symbol-function 'llm-decide)
               (lambda (_ questions context)
                 (cl-incf calls)
                 (pcase calls
                   (1 (list (cons 'action (make-llm-decision-choice
                                          :choice 'a0 :confidence 0.9))))
                   (2 (list (cons 'verified (make-llm-decision-bool
                                            :confidence 0.1))))
                   (3
                    (should (string-match-p "probability 0.1" context))
                    (should (= (length (llm-question-choice-choices
                                        (car questions))) 1))
                    (list (cons 'action (make-llm-decision-choice
                                         :choice 'a0 :confidence 0.9))))
                   (_ (ert-fail "Unexpected additional decision"))))))
      (let ((result (llm-test--run-decision-test
                     nil nil "" ""
                     '(:instructions "Inspect"
                       :actions ((verify "Text wraps" "Check")
                                 (fail "Text does not wrap" "Fail"))))))
        (should-not (llm-test-result-passed-p result))
        (should (= calls 3))))))

(ert-deftest llm-test-plan-fail-is-terminal ()
  "A chosen failure ends immediately without an overall pass judgment."
  (cl-letf (((symbol-function 'llm-test--eval-in-emacs)
             (lambda (&rest _) (prin1-to-string "frame")))
            ((symbol-function 'llm-decide)
             (lambda (&rest _)
               (list (cons 'action (make-llm-decision-choice
                                    :choice 'a1 :confidence 0.9))))))
    (let ((result (llm-test--run-decision-test
                   nil nil "setup" "test"
                   '(:instructions "Inspect"
                     :actions ((verify "Text wraps" "Check wrap")
                               (fail "Text did not wrap" "Fail wrap"))))))
      (should-not (llm-test-result-passed-p result))
      (should (equal (llm-test-result-reason result) "Text did not wrap")))))

(ert-deftest llm-test-decision-pending-setup-observes-selected-mode ()
  "Running a major mode in the wrong buffer does not complete setup."
  (let ((fundamental
         "{\"selected-window\":{\"number\":0},\"windows\":[{\"number\":0,\"mode\":\"fundamental-mode\"}]}")
        (text
         "{\"selected-window\":{\"number\":0},\"windows\":[{\"number\":0,\"mode\":\"text-mode\"}]}"))
    (should (equal (llm-test--decision-pending-setup
                    '(text-mode) '("Run text-mode") fundamental)
                   '(text-mode)))
    (should-not (llm-test--decision-pending-setup
                 '(text-mode) nil text))))

(ert-deftest llm-test-decision-pending-minor-mode ()
  "The requested minor mode must be active in the observed buffer."
  (let ((inactive
         "{\"selected-window\":{\"number\":0},\"windows\":[{\"number\":0,\"mode\":\"fundamental-mode\",\"minor-modes\":[]}]}")
        (active
         "{\"selected-window\":{\"number\":0},\"windows\":[{\"number\":0,\"mode\":\"fundamental-mode\",\"minor-modes\":[\"visual-line-mode\"]}]}"))
    (should (equal (llm-test--decision-pending-setup
                    '(visual-line-mode) '("Run visual-line-mode") inactive)
                   '(visual-line-mode)))
    (should-not (llm-test--decision-pending-setup
                 '(visual-line-mode) nil active))))

(ert-deftest llm-test-decision-setup-target-with-null-minibuffer ()
  "Apply the requested major mode after entering the target buffer."
  (let ((applied nil)
        (frame
         "{\"selected-window\":{\"number\":0,\"buffer\":\"test-buffer\"},\"windows\":[{\"number\":0,\"mode\":\"fundamental-mode\"}],\"minibuffer\":{\"active\":null}}"))
    (cl-letf (((symbol-function 'llm-test--eval-in-emacs)
               (lambda (_ _) (prin1-to-string frame)))
              ((symbol-function 'llm-test--decision-act)
               (lambda (_ action) (push action applied)))
              ((symbol-function 'sit-for) (lambda (&rest _) nil)))
      (llm-test--decision-complete-mode-setup
       nil "Open \"test-buffer\" in text-mode." '(text-mode)))
    (should (equal applied '((command text-mode))))))

(ert-deftest llm-test-provider-from-elisp ()
  "Provider Elisp should evaluate to the constructed provider."
  (should (eq (llm-test--provider-from-elisp "(progn 'test-provider)")
              'test-provider)))

(ert-deftest llm-test-provider-from-elisp-trailing-data ()
  "Provider Elisp with trailing forms should signal an error."
  (should-error (llm-test--provider-from-elisp "'one 'two")))

(ert-deftest llm-test-provider-from-environment ()
  "The provider should be read from `LLM_TEST_PROVIDER_ELISP'."
  (let ((process-environment (copy-sequence process-environment)))
    (setenv llm-test-provider-elisp-environment-variable
            "(progn 'env-provider)")
    (should (eq (llm-test--provider-from-environment)
                'env-provider))))

(ert-deftest llm-test-provider-from-environment-invalid ()
  "Invalid provider Elisp in the environment should fail clearly."
  (let ((process-environment (copy-sequence process-environment)))
    (setenv llm-test-provider-elisp-environment-variable "(")
    (should-error (llm-test--provider-from-environment))))

(ert-deftest llm-test-resolve-provider-precedence ()
  "Explicit providers should override variable and environment fallback."
  (let ((process-environment (copy-sequence process-environment))
        (llm-test-provider 'configured-provider))
    (setenv llm-test-provider-elisp-environment-variable
            "(progn 'env-provider)")
    (should (eq (llm-test--resolve-provider 'explicit-provider)
                'explicit-provider))
    (should (eq (llm-test--resolve-provider)
                'configured-provider))))

(ert-deftest llm-test-resolve-provider-missing ()
  "Missing provider configuration should signal a clear error."
  (let ((process-environment (copy-sequence process-environment))
        (llm-test-provider nil))
    (setenv llm-test-provider-elisp-environment-variable nil)
    (should-error (llm-test--resolve-provider))))

(ert-deftest llm-test-parse-simple-yaml ()
  "Parsing a simple YAML spec should produce the correct group struct."
  (let ((group (llm-test--parse-yaml-string
                "group: my tests\nsetup: do setup\ntests:\n  - description: test one\n  - description: test two\n")))
    (should (equal (llm-test-group-name group) "my tests"))
    (should (equal (llm-test-group-setup group) "do setup"))
    (should (= (length (llm-test-group-tests group)) 2))
    (should (equal (llm-test-spec-description (nth 0 (llm-test-group-tests group)))
                   "test one"))
    (should (equal (llm-test-spec-description (nth 1 (llm-test-group-tests group)))
                   "test two"))))

(ert-deftest llm-test-parse-no-setup ()
  "A YAML spec without setup should default to an empty string."
  (let ((group (llm-test--parse-yaml-string
                "group: no setup\ntests:\n  - description: a test\n")))
    (should (equal (llm-test-group-setup group) ""))
    (should (= (length (llm-test-group-tests group)) 1))))

(ert-deftest llm-test-parse-missing-group ()
  "Parsing YAML without a group key should signal an error."
  (should-error (llm-test--parse-yaml-string
                 "tests:\n  - description: orphan test\n")))

(ert-deftest llm-test-parse-missing-tests ()
  "Parsing YAML without tests should signal an error."
  (should-error (llm-test--parse-yaml-string
                 "group: empty\n")))

(ert-deftest llm-test-parse-file ()
  "Parsing a YAML file from disk should work."
  (let ((file (expand-file-name "testscripts/auto-fill-tests.yaml"
                                (file-name-directory (locate-library "llm-test")))))
    (let ((group (llm-test--parse-yaml-file file)))
      (should (equal (llm-test-group-name group) "auto-fill mode"))
      (should (= (length (llm-test-group-tests group)) 2)))))

(ert-deftest llm-test-load-directory ()
  "Loading a directory should find all YAML files."
  (let ((groups (llm-test-load-directory
                 (llm-test-test--testscripts-directory))))
    (should (= (length groups)
               (length (directory-files
                        (llm-test-test--testscripts-directory)
                        nil "\\.yaml\\'"))))))

;;; Slugify tests

(ert-deftest llm-test-parse-expected-failure ()
  "Parsing YAML with expected-failure should work."
  (let ((groups (llm-test--parse-yaml-string
                 "group: test\ntests:\n  - description: fail\n    expected-failure: true\n  - description: pass\n")))
    (should (llm-test-spec-expected-failure (nth 0 (llm-test-group-tests groups))))
    (should-not (llm-test-spec-expected-failure (nth 1 (llm-test-group-tests groups))))))

(ert-deftest llm-test-log-to-messages ()
  "Logging with llm-test-debug = t should call message."
  (let ((llm-test-debug t)
        (messages nil))
    (cl-letf (((symbol-function 'message)
               (lambda (format-string &rest args)
                 (push (apply #'format format-string args) messages))))
      (llm-test--log "hello %s" "world")
      (should (cl-some (lambda (m) (string-match-p "llm-test: \\[\\+[0-9.]+s\\] hello world" m))
                       messages)))))

(ert-deftest llm-test-log-to-file ()
  "Logging with llm-test--current-debug-file should write to file."
  (let ((temp-file (make-temp-file "llm-test-test-log-")))
    (unwind-protect
        (let ((llm-test--current-debug-file temp-file))
          (llm-test--log "hello %s" "file")
          (with-temp-buffer
            (insert-file-contents temp-file)
            (should (string-match-p "hello file\n" (buffer-string)))))
      (delete-file temp-file))))

(ert-deftest llm-test-resolve-debug-env ()
  "Resolving debug should check the environment."
  (let ((llm-test-debug nil)
        (llm-test-debug-environment-variable "LLM_TEST_DEBUG_TEST"))
    (setenv "LLM_TEST_DEBUG_TEST" "file")
    (should (eq (llm-test--resolve-debug) 'file))
    (setenv "LLM_TEST_DEBUG_TEST" "1")
    (should (eq (llm-test--resolve-debug) t))
    (setenv "LLM_TEST_DEBUG_TEST" nil)
    (should-not (llm-test--resolve-debug))))

(ert-deftest llm-test-slugify ()
  "Slugify should produce clean symbol names."
  (should (eq (llm-test--slugify "auto-fill mode") 'auto-fill-mode))
  (should (eq (llm-test--slugify "Basic Editing!") 'basic-editing-)))

;;; ERT registration tests

(ert-deftest llm-test-register-creates-ert-tests ()
  "Registering tests from a directory should create ERT test symbols."
  (should (ert-test-boundp 'llm-test/auto-fill-mode/1))
  (should (ert-test-boundp 'llm-test/auto-fill-mode/2))
  (should (ert-test-boundp 'llm-test/basic-editing/1))
  (should (ert-test-boundp 'llm-test/basic-editing/2))
  (should (ert-test-boundp 'llm-test/fido-mode-completion/1))
  (should (ert-test-boundp 'llm-test/fido-mode-completion/2))
  (should (ert-test-boundp 'llm-test/visual-line-mode/1)))

;;; Subprocess control tests

(ert-deftest llm-test-emacs-subprocess-eval ()
  "Starting a fresh Emacs and evaluating elisp should work."
  (let ((info (llm-test--start-emacs)))
    (unwind-protect
        (progn
          (should (equal (llm-test--eval-in-emacs info "(+ 1 2)") "3"))
          (should (equal (llm-test--eval-in-emacs info "(+ 10 20)") "30")))
      (llm-test--stop-emacs info))))

(ert-deftest llm-test-emacs-subprocess-isolation ()
  "The test Emacs should be a clean -Q instance without user config."
  (let ((info (llm-test--start-emacs)))
    (unwind-protect
        ;; In emacs -Q, user-init-file should be nil
        (should (equal (llm-test--eval-in-emacs info "user-init-file") "nil"))
      (llm-test--stop-emacs info))))

(ert-deftest llm-test-visible-buffer-contents ()
  "Window-start/window-end should return only visible content in the frame."
  (let ((info (llm-test--start-emacs)))
    (unwind-protect
        (progn
          ;; Insert 100 lines into a buffer — more than the 40-line frame.
          (llm-test--eval-in-emacs
           info
           (concat "(progn"
                   "  (switch-to-buffer \"*test-visible*\")"
                   "  (dotimes (i 100)"
                   "    (insert (format \"line %d\\n\" i)))"
                   "  (goto-char (point-min)))"))
          ;; The total buffer has 100 lines, but the window shows ~40.
          (let ((total-lines
                 (string-to-number
                  (llm-test--eval-in-emacs
                   info
                   "(with-current-buffer \"*test-visible*\" (count-lines (point-min) (point-max)))")))
                (visible (llm-test-test--selected-window-contents info)))
            (should (= total-lines 100))
            ;; Visible content should be non-empty and no longer than the buffer.
            (should visible)
            (should (> (length visible) 0))
            (should (<= (length (split-string visible "\n" t)) 100))))
      (llm-test--stop-emacs info))))

(ert-deftest llm-test-visible-buffer-contents-include-overlay-after-string ()
  "Overlay after-strings should appear in captured visible contents."
  (let ((info (llm-test--start-emacs)))
    (unwind-protect
        (progn
          (llm-test--eval-in-emacs
           info
           (concat "(progn"
                   "  (switch-to-buffer \"*test-overlay-after*\")"
                   "  (erase-buffer)"
                   "  (insert \"alpha\\nbeta\")"
                   "  (goto-char (point-min))"
                   "  (forward-line 1)"
                   "  (let ((ov (make-overlay (point) (point))))"
                   "    (overlay-put ov 'after-string \"\\n>> placeholder\"))"
                   "  (goto-char (point-min)))"))
          (let ((visible (llm-test-test--selected-window-contents info)))
            (should (string-match-p "alpha" visible))
            (should (string-match-p ">> placeholder" visible))
            (should (string-match-p "beta" visible))))
      (llm-test--stop-emacs info))))

(ert-deftest llm-test-visible-buffer-contents-include-overlay-display-string ()
  "Overlay display strings should appear in captured visible contents."
  (let ((info (llm-test--start-emacs)))
    (unwind-protect
        (progn
          (llm-test--eval-in-emacs
           info
           (concat "(progn"
                   "  (switch-to-buffer \"*test-overlay-display*\")"
                   "  (erase-buffer)"
                   "  (insert \"alpha beta\")"
                   "  (let ((ov (make-overlay (point-min) (+ (point-min) 5))))"
                   "    (overlay-put ov 'display \"[shown]\"))"
                   "  (goto-char (point-min)))"))
          (let ((visible (llm-test-test--selected-window-contents info)))
            (should (string-match-p "\\[shown\\]" visible))
            (should (string-match-p "beta" visible))
            (should-not (string-match-p "alpha" visible))))
      (llm-test--stop-emacs info))))

(ert-deftest llm-test-visible-buffer-contents-include-overlay-display-placeholder ()
  "Non-string overlay display specs should use a display placeholder."
  (let ((info (llm-test--start-emacs)))
    (unwind-protect
        (progn
          (llm-test--eval-in-emacs
           info
           (concat "(progn"
                   "  (switch-to-buffer \"*test-overlay-display-placeholder*\")"
                   "  (erase-buffer)"
                   "  (insert \"alpha beta\")"
                   "  (let ((ov (make-overlay (point-min) (+ (point-min) 5))))"
                   "    (overlay-put ov 'display '(space :width 3)))"
                   "  (goto-char (point-min)))"))
          (let ((visible (llm-test-test--selected-window-contents info)))
            (should (string-match-p "\\[display\\]" visible))
            (should (string-match-p "beta" visible))
            (should-not (string-match-p "alpha" visible))))
      (llm-test--stop-emacs info))))

(ert-deftest llm-test-visible-buffer-contents-include-display-text-property ()
  "Display text properties should replace the underlying buffer text."
  (let ((info (llm-test--start-emacs)))
    (unwind-protect
        (progn
          (llm-test--eval-in-emacs
           info
           (concat "(progn"
                   "  (switch-to-buffer \"*test-display-text-property*\")"
                   "  (erase-buffer)"
                   "  (insert \"alpha beta\")"
                   "  (put-text-property (point-min) (+ (point-min) 5) 'display \"[shown]\")"
                   "  (goto-char (point-min)))"))
          (let ((visible (llm-test-test--selected-window-contents info)))
            (should (string-match-p "\\[shown\\]" visible))
            (should (string-match-p "beta" visible))
            (should-not (string-match-p "alpha" visible))))
      (llm-test--stop-emacs info))))

(ert-deftest llm-test-visible-buffer-contents-keep-adjacent-display-text-runs ()
  "Adjacent identical display text-property runs should not collapse together."
  (let ((info (llm-test--start-emacs)))
    (unwind-protect
        (progn
          (llm-test--eval-in-emacs
           info
           (concat "(progn"
                   "  (switch-to-buffer \"*test-adjacent-display-runs*\")"
                   "  (erase-buffer)"
                   "  (insert \"ab\")"
                   "  (put-text-property (point-min) (1+ (point-min)) 'display \"[shown]\")"
                   "  (put-text-property (1+ (point-min)) (+ (point-min) 2) 'display \"[shown]\")"
                   "  (goto-char (point-min)))"))
          (should (equal (llm-test-test--selected-window-contents info)
                         "[shown][shown]")))
      (llm-test--stop-emacs info))))

(ert-deftest llm-test-visible-buffer-contents-keep-adjacent-display-placeholders ()
  "Adjacent non-string display text-property runs should not collapse."
  (let ((info (llm-test--start-emacs)))
    (unwind-protect
        (progn
          (llm-test--eval-in-emacs
           info
           (concat "(progn"
                   "  (switch-to-buffer \"*test-adjacent-display-placeholders*\")"
                   "  (erase-buffer)"
                   "  (insert \"ab\")"
                   "  (put-text-property (point-min) (1+ (point-min)) 'display '(space :width 2))"
                   "  (put-text-property (1+ (point-min)) (+ (point-min) 2) 'display '(space :width 3))"
                   "  (goto-char (point-min)))"))
          (should (equal (llm-test-test--selected-window-contents info)
                         "[display][display]")))
      (llm-test--stop-emacs info))))

(ert-deftest llm-test-visible-buffer-contents-include-after-string-between-displays ()
  "Display transitions should keep after-strings at the handoff boundary."
  (let ((info (llm-test--start-emacs)))
    (unwind-protect
        (progn
          (llm-test--eval-in-emacs
           info
           (concat "(progn"
                   "  (switch-to-buffer \"*test-display-after-transition*\")"
                   "  (erase-buffer)"
                   "  (insert \"abcdefghij\")"
                   "  (let ((outer (make-overlay (point-min) (+ (point-min) 10)))"
                   "        (inner (make-overlay (+ (point-min) 4) (+ (point-min) 6))))"
                   "    (overlay-put outer 'display \"[outer]\")"
                   "    (overlay-put inner 'display \"[inner]\")"
                   "    (overlay-put inner 'after-string \"!\"))"
                   "  (goto-char (point-min)))"))
          (should (equal (llm-test-test--selected-window-contents info)
                         "[outer][inner]![outer]")))
      (llm-test--stop-emacs info))))

(ert-deftest llm-test-visible-buffer-contents-handle-same-start-overlays ()
  "More nested same-start display overlays should win first."
  (let ((info (llm-test--start-emacs)))
    (unwind-protect
        (progn
          (llm-test--eval-in-emacs
           info
           (concat "(progn"
                   "  (switch-to-buffer \"*test-same-start-display*\")"
                   "  (erase-buffer)"
                   "  (insert \"abcdefghij\")"
                   "  (let ((outer (make-overlay (point-min) (+ (point-min) 10)))"
                   "        (inner (make-overlay (point-min) (+ (point-min) 5))))"
                   "    (overlay-put outer 'display \"[outer]\")"
                   "    (overlay-put inner 'display \"[inner]\"))"
                   "  (goto-char (point-min)))"))
          (should (equal (llm-test-test--selected-window-contents info)
                         "[inner][outer]")))
      (llm-test--stop-emacs info))))

(ert-deftest llm-test-visible-buffer-contents-handle-same-end-overlays ()
  "More nested same-end display overlays should win last."
  (let ((info (llm-test--start-emacs)))
    (unwind-protect
        (progn
          (llm-test--eval-in-emacs
           info
           (concat "(progn"
                   "  (switch-to-buffer \"*test-same-end-display*\")"
                   "  (erase-buffer)"
                   "  (insert \"abcdefghij\")"
                   "  (let ((outer (make-overlay (point-min) (+ (point-min) 10)))"
                   "        (inner (make-overlay (+ (point-min) 5) (+ (point-min) 10))))"
                   "    (overlay-put outer 'display \"[outer]\")"
                   "    (overlay-put inner 'display \"[inner]\"))"
                   "  (goto-char (point-min)))"))
          (should (equal (llm-test-test--selected-window-contents info)
                         "[outer][inner]")))
      (llm-test--stop-emacs info))))

(ert-deftest llm-test-selected-window-prefers-json-true ()
  "Selected-window lookup should find the window matching selected-window number."
  (let* ((state (json-parse-string
                 (concat "{\"selected-window\":{\"number\":1,\"buffer\":\"B\"},"
                         "\"windows\":["
                         "{\"number\":0,\"buffer\":\"A\",\"lines\":[\"first\"]},"
                         "{\"number\":1,\"buffer\":\"B\",\"lines\":[\"second\"]}"
                         "]}")
                 :object-type 'alist
                 :array-type 'list))
         (selected (llm-test-test--selected-window state)))
    (should (equal (alist-get "buffer" selected nil nil #'string=)
                   "B"))))

(ert-deftest llm-test-chat-command-rejects-evaluation ()
  "Removing the Lisp tool also excludes interactive evaluation commands."
  (let* ((tools (llm-test--make-tools nil (list nil)))
         (command (seq-find (lambda (tool)
                              (equal (llm-tool-name tool) "run-command")) tools)))
    (dolist (name '("eval-expression" "pp-eval-expression" "ielm" "load-file"
                    "switch-to-buffer) (eval-buffer"))
      (should-error (funcall (llm-tool-function command) #'ignore name)))
    (should (llm-test--user-command-p "org-todo"))))

(ert-deftest llm-test-planner-rejects-unbound-key ()
  "A provider ignoring the schema must not introduce invented keyboard text."
  (cl-letf (((symbol-function 'llm-capabilities)
             (lambda (_) '(json-response)))
            ((symbol-function 'llm-test--planning-reference)
             (lambda (&rest _) '(:commands ("next-line") :keys ("C-n"))))
            ((symbol-function 'llm-chat-async)
             (lambda (_provider _prompt success _error)
               (funcall success
                        "{\"instructions\":\"Move\",\"stages\":[{\"goal\":\"Moved\",\"actions\":[{\"kind\":\"key\",\"value\":\"M- consulted <\",\"description\":\"Move\",\"optional\":false}],\"checks\":[\"Moved\"]}]}")
               nil)))
    (should-error (llm-test--plan-decision-actions nil "" "" t))))

(ert-deftest llm-test-minibuffer-input-preserves-literal-text ()
  "Completion keys must not consume spaces or punctuation in literal input."
  (let ((info (llm-test--start-emacs)))
    (unwind-protect
        (progn
          (llm-test--eval-in-emacs
           info "(progn (setq kill-ring '(\"original\"))
                  (run-at-time 0 nil (lambda ()
                    (completing-read \"Value: \" nil))))")
          (sit-for 0.1)
          (llm-test--decision-act info '(minibuffer-input "foo bar?" "Reply"))
          (let* ((state (read (llm-test--eval-in-emacs
                              info llm-test--frame-state-elisp)))
                 (frame (json-parse-string state :object-type 'alist)))
            (should (equal (alist-get 'input (alist-get 'minibuffer frame))
                           "foo bar?")))
          (should (equal (read (llm-test--eval-in-emacs info "kill-ring"))
                         '("original"))))
      (llm-test--stop-emacs info))))

(ert-deftest llm-test-frame-highlights-distinguish-display-changes ()
  "A face marks visible text without claiming that replacement text is raw."
  (let ((info (llm-test--start-emacs)))
    (unwind-protect
        (progn
          (llm-test--eval-in-emacs
           info "(progn (switch-to-buffer \"highlight\")
                   (insert \"alpha red omega\")
                   (setq llm-test-test-overlay (make-overlay 7 10))
                   (overlay-put llm-test-test-overlay 'face 'query-replace))")
          (let* ((state (read (llm-test--eval-in-emacs
                              info llm-test--frame-state-elisp)))
                 (frame (json-parse-string state :object-type 'alist
                                          :false-object nil))
                 (window (aref (alist-get 'windows frame) 0))
                 (highlight (aref (alist-get 'highlights window) 0)))
            (should-not (alist-get 'display-transformed window))
            (should (equal (alist-get 'text highlight) "red")))
          (llm-test--eval-in-emacs
           info "(overlay-put llm-test-test-overlay 'display \"blue\")")
          (let* ((state (read (llm-test--eval-in-emacs
                              info llm-test--frame-state-elisp)))
                 (frame (json-parse-string state :object-type 'alist))
                 (window (aref (alist-get 'windows frame) 0)))
            (should (alist-get 'display-transformed window))))
      (llm-test--stop-emacs info))))

(ert-deftest llm-test-frame-distinguishes-timed-input-polling ()
  "Anonymous timed polling cannot present a stale message as a key question."
  (let ((info (llm-test--start-emacs)))
    (unwind-protect
        (progn
          (llm-test--eval-in-emacs
           info "(run-at-time 0 nil (lambda ()
                   (message \"Old status\") (read-event nil nil 0.5)))")
          (sit-for 0.1)
          (let* ((state (read (llm-test--eval-in-emacs
                              info llm-test--frame-state-elisp)))
                 (frame (json-parse-string state :object-type 'alist
                                          :null-object nil)))
            (should-not (alist-get 'input-request frame))
            (should (= (alist-get 'pending-display frame) 0.5))))
      (llm-test--stop-emacs info))))

(ert-deftest llm-test-frame-observes-single-key-prompt ()
  "A pending echo-area key question is visible without a minibuffer."
  (let ((info (llm-test--start-emacs)))
    (unwind-protect
        (progn
          (llm-test--eval-in-emacs
           info "(run-at-time 0 nil (lambda ()
                   (message \"Choose a or b\") (read-event)))")
          (sit-for 0.1)
          (let* ((state (read (llm-test--eval-in-emacs
                              info llm-test--frame-state-elisp)))
                 (frame (json-parse-string state :object-type 'alist))
                 (request (alist-get 'input-request frame)))
            (should (equal (alist-get 'kind request) "key"))
            (should (equal (alist-get 'prompt request) "Choose a or b")))
          (llm-test--decision-act info '(key "a" "Answer"))
          (sit-for 0.1)
          (let* ((state (read (llm-test--eval-in-emacs
                              info llm-test--frame-state-elisp)))
                 (frame (json-parse-string state :object-type 'alist
                                          :null-object nil)))
            (should-not (alist-get 'input-request frame))))
      (llm-test--stop-emacs info))))

(ert-deftest llm-test-frame-key-routing-uses-selected-buffer ()
  "Report local mode bindings rather than the server evaluation buffer's map."
  (let ((info (llm-test--start-emacs)))
    (unwind-protect
        (progn
          (llm-test--eval-in-emacs
           info "(progn (switch-to-buffer \"routing\") (org-mode)
                        (setq llm-test--observed-keys '(\"C-c C-t\")))")
          (let* ((state (read (llm-test--eval-in-emacs
                              info llm-test--frame-state-elisp)))
                 (frame (json-parse-string state :object-type 'alist)))
            (should (equal (alist-get 'C-c\ C-t
                                      (alist-get 'key-bindings frame))
                           "org-todo"))))
      (llm-test--stop-emacs info))))

(ert-deftest llm-test-chat-tools-exclude-elisp ()
  "Neither direct chat nor fallback chat can request Lisp evaluation."
  (let ((tools (llm-test--make-tools nil (list nil))))
    (should-not (seq-find (lambda (tool)
                            (equal (llm-tool-name tool) "eval-elisp"))
                          tools))
    (should (seq-find (lambda (tool)
			(equal (llm-tool-name tool) "run-command")) tools))))

(ert-deftest llm-test-suggestions-accumulate ()
  "The suggest-improvement tool should accumulate suggestions."
  (let* ((suggestions (list nil))
         (tools (llm-test--make-tools
                 '(:server-name "x" :socket-dir "/tmp")
                 suggestions))
         (tool (seq-find (lambda (t) (equal (llm-tool-name t) "suggest-improvement"))
                         tools)))
    (should tool)
    ;; Async tools take a callback as the first argument.
    (funcall (llm-tool-function tool) #'ignore "suggestion one")
    (funcall (llm-tool-function tool) #'ignore "suggestion two")
    (should (equal (cdr suggestions) '("suggestion one" "suggestion two")))))

(ert-deftest llm-test-send-keys-nonblocking ()
  "send-keys via unread-command-events should handle prompting commands."
  (let ((info (llm-test--start-emacs)))
    (unwind-protect
        (progn
          ;; Set up a buffer with a command that calls completing-read.
          (llm-test--eval-in-emacs
           info
           "(progn
              (switch-to-buffer \"test-nb\")
              (local-set-key (kbd \"q\")
                (lambda () (interactive)
                  (insert (completing-read \"Pick: \" '(\"alpha\" \"beta\"))))))")
          ;; Queue "q" via unread-command-events — returns immediately.
          (let ((result (llm-test--eval-in-emacs
                         info
                         "(progn
                            (setq unread-command-events
                                  (append unread-command-events
                                          (listify-key-sequence (kbd \"q\"))))
                            \"keys queued\")")))
            (should (equal result "\"keys queued\""))
            ;; The daemon command loop processes "q", entering completing-read.
            (sleep-for 1.0)
            ;; The minibuffer should now be active with the prompt.
            (let ((mb (llm-test--eval-in-emacs
                       info
                       "(if (active-minibuffer-window)
                            \"minibuffer-active\"
                          \"no-minibuffer\")")))
              (should (equal mb "\"minibuffer-active\"")))
            ;; Feed the response into the active prompt.
            (llm-test--eval-in-emacs
             info
             "(setq unread-command-events
                    (append unread-command-events
                            (listify-key-sequence (kbd \"a l p h a RET\"))))")
            ;; Wait for completing-read to consume the events.
            (sleep-for 1.0)
            ;; The buffer should now contain "alpha".
            (let ((contents (llm-test--eval-in-emacs
                             info
                             "(with-current-buffer \"test-nb\"
                                (buffer-string))")))
              (should (equal contents "\"alpha\"")))))
      (llm-test--stop-emacs info))))

(ert-deftest llm-test-report-result-pass ()
  "A passing result with no suggestions should not signal."
  (let ((result (make-llm-test-result :passed-p t :reason "ok"
                                      :suggestions nil)))
    ;; Should not error.
    (llm-test--report-result result)))

(ert-deftest llm-test-report-result-fail ()
  "A failing result should call ert-fail."
  (let ((result (make-llm-test-result :passed-p nil :reason "bad"
                                      :suggestions nil)))
    (should-error (llm-test--report-result result) :type 'ert-test-failed)))

(ert-deftest llm-test-report-result-warnings-as-errors ()
  "With warnings-as-errors, suggestions on a pass should fail."
  (let ((llm-test-warnings-as-errors t)
        (result (make-llm-test-result :passed-p t :reason "ok"
                                      :suggestions '("fix this"))))
    (should-error (llm-test--report-result result) :type 'ert-test-failed)))

(ert-deftest llm-test-report-result-suggestions-no-error ()
  "Without warnings-as-errors, suggestions on a pass should not fail."
  (let ((llm-test-warnings-as-errors nil)
        (result (make-llm-test-result :passed-p t :reason "ok"
                                      :suggestions '("fix this"))))
    ;; Should not error.
    (llm-test--report-result result)))

(provide 'llm-test-test)
;;; llm-test-test.el ends here
