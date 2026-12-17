(in-package #:steer-protocol/tests)

(defun %tmpdir (prefix)
  (let ((root (uiop:ensure-directory-pathname
               (merge-pathnames (format nil "~a-~a/" prefix (random 100000000))
                                (scratch-root)))))
    (ensure-directories-exist root)
    root))

(defun %cleanup-tmpdir (root)
  ;; Windows git objects are often read-only; failing cleanup is not a
  ;; product bug. Swallow DELETE-FILE-ERROR so the suite can finish.
  (ignore-errors
   (uiop:delete-directory-tree root :validate t :if-does-not-exist :ignore)))

(defun %make-skill (name body &optional description)
  (steer-protocol:make-steer-skill name :body body :description description))

(deftest file-skill-store-save-versions-rollback
  (let ((root (%tmpdir "steer-file")))
    (unwind-protect
         (let* ((store (steer-protocol:make-file-skill-store root))
                (v1 (steer-protocol:save-skill-version
                     store (%make-skill "review" "first body" "v1")
                     :provenance '(:eval-run "r1")))
                (v2 (steer-protocol:save-skill-version
                     store (%make-skill "review" "second body" "v2")
                     :provenance '(:eval-run "r2" :improvement-cycle "c1")))
                (vers (steer-protocol:skill-versions store "review")))
           (ok (steer-protocol:skill-version-p v1))
           (ok (steer-protocol:skill-version-p v2))
           (ok (equal "1" (steer-protocol:skill-version-id v1)))
           (ok (equal "2" (steer-protocol:skill-version-id v2)))
           (ok (equal '(:eval-run "r2" :improvement-cycle "c1")
                      (steer-protocol:skill-version-provenance v2)))
           (ok (= 2 (length vers)))
           (ok (equal "2" (steer-protocol:skill-version-id (first vers))))
           (ok (search "second body"
                       (steer-protocol:steer-directive-body
                        (steer-protocol:load-skill-version store "review" "2"))))
           (ok (search "first body"
                       (steer-protocol:steer-directive-body
                        (steer-protocol:load-skill-version store "review" v1))))
           (let ((rolled (steer-protocol:rollback-skill store "review" "1")))
             (ok (search "first body"
                         (steer-protocol:steer-directive-body rolled)))
             (ok (search "first body"
                         (uiop:read-file-string
                          (merge-pathnames "review/SKILL.md" root))))))
      (%cleanup-tmpdir root))))

(deftest file-skill-store-unknown-version
  (let ((root (%tmpdir "steer-file-miss")))
    (unwind-protect
         (let ((store (steer-protocol:make-file-skill-store root)))
           (steer-protocol:save-skill-version
            store (%make-skill "x" "only"))
           (ok (signals (steer-protocol:load-skill-version store "x" "99")
                        'steer-protocol:steer-unknown-version)))
      (%cleanup-tmpdir root))))

(defun %init-git-repo (root)
  (let ((process-protocol:*process-backend*
          (process-backend-uiop:make-uiop-process-backend)))
    (process-protocol:run '("git" "init") :directory root
                          :output nil :error-output nil)
    (process-protocol:run '("git" "config" "commit.gpgsign" "false")
                          :directory root :output nil :error-output nil))
  root)

(deftest git-skill-store-save-versions-rollback
  (if (not (steer-protocol:git-available-p))
      (skip "git not available")
      (let ((root (%tmpdir "steer-git")))
        (unwind-protect
             (progn
               (%init-git-repo root)
               (let* ((store (steer-protocol:make-git-skill-store root))
                      (v1 (steer-protocol:save-skill-version
                           store (%make-skill "review" "git first")
                           :provenance '(:eval-run "g1")))
                      (v2 (steer-protocol:save-skill-version
                           store (%make-skill "review" "git second")
                           :provenance '(:eval-run "g2")))
                      (vers (steer-protocol:skill-versions store "review")))
                 (ok (plusp (length (steer-protocol:skill-version-id v1))))
                 (ok (plusp (length (steer-protocol:skill-version-id v2))))
                 (ok (not (equal (steer-protocol:skill-version-id v1)
                                 (steer-protocol:skill-version-id v2))))
                 (ok (= 2 (length vers)))
                 (ok (equal (steer-protocol:skill-version-id v2)
                            (steer-protocol:skill-version-id (first vers))))
                 (ok (equal '(:eval-run "g2")
                            (steer-protocol:skill-version-provenance (first vers))))
                 (ok (search "git first"
                             (steer-protocol:steer-directive-body
                              (steer-protocol:load-skill-version
                               store "review" v1))))
                 (let ((rolled (steer-protocol:rollback-skill
                                store "review" v1)))
                   (ok (search "git first"
                               (steer-protocol:steer-directive-body rolled))))))
          (%cleanup-tmpdir root)))))

;;; #4: git runs through process-protocol (the bound *PROCESS-BACKEND*, else
;;; process-backend-uiop); output is decoded as UTF-8.

(defclass %fake-process-backend (process-protocol:process-backend)
  ((calls :initform nil :accessor %fake-calls)
   (code :initarg :code :initform 0 :reader %fake-code)))

(defmethod process-protocol:backend-run ((backend %fake-process-backend) command
                                         &rest keys &key &allow-other-keys)
  (push (cons command keys) (%fake-calls backend))
  (values (%fake-code backend) "" ""))

(deftest git-available-p-uses-process-protocol
  (let ((process-protocol:*process-backend*
          (make-instance '%fake-process-backend :code 0)))
    (ok (steer-protocol:git-available-p))
    (ok (equal '("git" "--version")
               (car (first (%fake-calls process-protocol:*process-backend*))))))
  (let ((process-protocol:*process-backend*
          (make-instance '%fake-process-backend :code 1)))
    (ng (steer-protocol:git-available-p))))

(deftest git-store-runs-git-through-process-protocol
  (let* ((root (%tmpdir "steer-git-fake"))
         (fake (make-instance '%fake-process-backend))
         (process-protocol:*process-backend* fake))
    (unwind-protect
         (progn
           (steer-protocol:save-skill-version
            (steer-protocol:make-git-skill-store root) (%make-skill "r" "body"))
           (let ((calls (reverse (%fake-calls fake))))
             (ok (equal "add" (second (car (first calls)))))
             (ok (every (lambda (c) (equal "git" (first (car c)))) calls))
             (ok (every (lambda (c)
                          (equal (uiop:ensure-directory-pathname root)
                                 (uiop:ensure-directory-pathname
                                  (getf (cdr c) :directory))))
                        calls))
             (ok (every (lambda (c) (eq :string (getf (cdr c) :output))) calls))))
      (%cleanup-tmpdir root))))

(deftest git-skill-store-utf-8-provenance
  (if (not (steer-protocol:git-available-p))
      (skip "git not available")
      (let ((root (%tmpdir "steer-git-utf8")))
        (unwind-protect
             (progn
               (%init-git-repo root)
               (let ((store (steer-protocol:make-git-skill-store root)))
                 (steer-protocol:save-skill-version
                  store (%make-skill "utf8-review" "тело λ")
                  :provenance '(:eval-run "прогон-λ"))
                 (ok (equal '(:eval-run "прогон-λ")
                            (steer-protocol:skill-version-provenance
                             (first (steer-protocol:skill-versions store "utf8-review")))))))
          (%cleanup-tmpdir root)))))

;;; #9: a skill name is one safe path segment; version ids are checked.

(defun %files-under (dir)
  (remove-if #'uiop:directory-pathname-p
             (directory (merge-pathnames "**/*.*" dir))))

(deftest-parametrize store-refuses-unsafe-skill-names
    ((name)
     :ids ("dotdot" "dotdot-deep" "absolute" "nested" "backslash" "dot"
           "dotdot-only" "empty" "dash" "wild")
     ("../x") ("../../escaped/evil") (:absolute) ("a/b") ("a\\b") (".")
     ("..") ("") ("-rf") ("*"))
  (let* ((base (%tmpdir "steer-names"))
         (root (merge-pathnames "store/" base))
         (name (if (eq name :absolute)
                   (uiop:native-namestring (merge-pathnames "abs-evil" base))
                   name))
         (store (steer-protocol:make-file-skill-store root)))
    (unwind-protect
         (progn
           (ok (signals (steer-protocol:save-skill-version
                         store (%make-skill name "evil")
                         :provenance '(:eval-run "x"))
                        'steer-protocol:steer-skill-store-error))
           (ok (null (%files-under base)) "nothing written")
           (ok (signals (steer-protocol:skill-versions store name)
                        'steer-protocol:steer-skill-store-error))
           (ok (signals (steer-protocol:load-skill-version store name "1")
                        'steer-protocol:steer-skill-store-error))
           (ok (signals (steer-protocol:rollback-skill store name "1")
                        'steer-protocol:steer-skill-store-error)))
      (%cleanup-tmpdir base))))

(deftest file-store-refuses-non-numeric-version
  (let ((root (%tmpdir "steer-file-ids")))
    (unwind-protect
         (let ((store (steer-protocol:make-file-skill-store root)))
           (steer-protocol:save-skill-version store (%make-skill "x" "only"))
           (ok (signals (steer-protocol:load-skill-version store "x" "1junk")
                        'steer-protocol:steer-unknown-version)))
      (%cleanup-tmpdir root))))

(deftest git-store-refuses-option-like-version
  (if (not (steer-protocol:git-available-p))
      (skip "git not available")
      (let ((root (%tmpdir "steer-git-ids")))
        (unwind-protect
             (progn
               (%init-git-repo root)
               (let ((store (steer-protocol:make-git-skill-store root)))
                 (steer-protocol:save-skill-version store (%make-skill "r" "one"))
                 (ok (signals (steer-protocol:rollback-skill store "r" "-f")
                              'steer-protocol:steer-unknown-version)
                     "an option is not a version")
                 (ok (signals (steer-protocol:load-skill-version
                               store "r" "--output=leak")
                              'steer-protocol:steer-unknown-version))
                 (ok (null (probe-file (merge-pathnames "leak" root))))))
          (%cleanup-tmpdir root)))))

;;; #10: provenance files are read without evaluation or interning.

(defvar *pwned* nil)

(deftest file-store-provenance-no-read-eval
  (let ((root (%tmpdir "steer-prov")))
    (unwind-protect
         (let ((store (steer-protocol:make-file-skill-store root)))
           (steer-protocol:save-skill-version store (%make-skill "ok" "body")
                                              :provenance '(:eval-run "r1"))
           (with-open-file (s (merge-pathnames "ok/SKILL.md.1.provenance" root)
                              :direction :output :if-exists :supersede)
             (write-string "#.(setf steer-protocol/tests::*pwned* :code-ran)" s))
           (setf *pwned* nil)
           (let ((v (first (steer-protocol:skill-versions store "ok"))))
             (ok (null *pwned*) "#. not evaluated")
             (ok (null (steer-protocol:skill-version-provenance v))))
           (setf *pwned* nil)
           (steer-protocol:rollback-skill store "ok" "1")
           (ok (null *pwned*) "rollback does not evaluate either")
           (with-open-file (s (merge-pathnames "ok/SKILL.md.1.provenance" root)
                              :direction :output :if-exists :supersede)
             (format s "(:eval-run \"r1\" :prov-unique-key-7h2q 1)~%"))
           (let ((p (steer-protocol:skill-version-provenance
                     (first (steer-protocol:skill-versions store "ok")))))
             (ok (equal "r1" (getf p :eval-run)) "known keywords read back")
             (ok (null (find-symbol "PROV-UNIQUE-KEY-7H2Q" :keyword))
                 "unknown keys are not interned")))
      (%cleanup-tmpdir root))))

;;; #11: saving keeps tool descriptions and parameter schemas.

(deftest save-keeps-tool-descriptions-and-parameters
  (let ((root (%tmpdir "steer-tools")))
    (unwind-protect
         (let* ((src (merge-pathnames "src/SKILL.md" root))
                (store (steer-protocol:make-file-skill-store
                        (merge-pathnames "store/" root))))
           (ensure-directories-exist src)
           (with-open-file (s src :direction :output)
             (format s "~{~a~%~}"
                     '("---"
                       "name: tooly"
                       "tools:"
                       "  - name: lookup"
                       "    description: Look up a symbol"
                       "    parameters:"
                       "      type: object"
                       "      properties:"
                       "        symbol:"
                       "          type: string"
                       "  - grep"
                       "---"
                       "Body.")))
           (steer-protocol:save-skill-version store (steer-protocol:load-skill src))
           (let* ((again (steer-protocol:load-skill
                          (merge-pathnames "store/tooly/SKILL.md" root)))
                  (tools (steer-protocol:skill-tools again))
                  (lookup (first tools))
                  (params (llm-protocol:llm-tool-parameters lookup)))
             (ok (equal '("lookup" "grep")
                        (mapcar #'llm-protocol:llm-tool-name tools)))
             (ok (equal "Look up a symbol" (llm-protocol:llm-tool-description lookup)))
             (ok (hash-table-p params))
             (ok (equal "object" (gethash "type" params)))
             (ok (equal "string"
                        (gethash "type" (gethash "symbol" (gethash "properties" params)))))
             (ok (null (llm-protocol:llm-tool-description (second tools))))
             (ok (equal "Body." (steer-protocol:steer-directive-body again)))))
      (%cleanup-tmpdir root))))
