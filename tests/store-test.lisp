(in-package #:steer-protocol/tests)

(defun %tmpdir (prefix)
  (let ((root (uiop:ensure-directory-pathname
               (merge-pathnames (format nil "~a-~a/" prefix (random 100000000))
                                (uiop:temporary-directory)))))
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
