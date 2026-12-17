(in-package #:steer-protocol)

;;; Versioned skill store. Default backend writes SKILL.md and shells git
;;; through process-protocol (the bound *process-backend*, else process-backend-uiop).
;;; file-skill-store keeps numbered SKILL.md.<n> files for git-less tests.

(defclass skill-store ()
  ((root :initarg :root :accessor skill-store-root)))

(defun skill-store-p (x)
  (typep x 'skill-store))

(defclass file-skill-store (skill-store) ())

(defclass git-skill-store (file-skill-store) ())

(defun make-file-skill-store (root)
  (make-instance 'file-skill-store
                 :root (uiop:ensure-directory-pathname root)))

(defun make-git-skill-store (root)
  (make-instance 'git-skill-store
                 :root (uiop:ensure-directory-pathname root)))

(defclass skill-version ()
  ((id :initarg :id :accessor skill-version-id)
   (timestamp :initarg :timestamp :accessor skill-version-timestamp :initform nil)
   (provenance :initarg :provenance :accessor skill-version-provenance
               :initform nil)
   (name :initarg :name :accessor skill-version-name :initform nil)))

(defun make-skill-version (&key id timestamp provenance name)
  (make-instance 'skill-version
                 :id id :timestamp timestamp
                 :provenance provenance :name name))

(defun skill-version-p (x)
  (typep x 'skill-version))

(defgeneric save-skill-version (store skill &key provenance)
  (:documentation "Persist SKILL as a new version. → skill-version.
   PROVENANCE is a plist (improvement-cycle / eval-run ids, …)."))

(defgeneric skill-versions (store name &key)
  (:documentation "Version records for NAME, newest first."))

(defgeneric rollback-skill (store name version &key)
  (:documentation "Restore NAME's working file to VERSION. → directive."))

(defgeneric load-skill-version (store name version &key)
  (:documentation "Load NAME at VERSION without changing the working file."))

(defun %process-backend ()
  "The bound PROCESS-PROTOCOL:*PROCESS-BACKEND*, else a PROCESS-BACKEND-UIOP one."
  (or process-protocol:*process-backend*
      (process-backend-uiop:make-uiop-process-backend)))

(defun git-available-p ()
  "T when `git --version` exits 0. NIL when git is missing or cannot start."
  (handler-case
      (eql 0 (process-protocol:run '("git" "--version")
                                   :backend (%process-backend)
                                   :output nil :error-output nil))
    (process-protocol:process-error () nil)))

(defparameter *unsafe-skill-name-chars* "/\\:*?[]{}~"
  "Characters a skill name may not hold: separators and wild/expansion syntax.")

(defun %safe-skill-name-p (name)
  "NAME is one plain path segment: a non-empty string, not `.` or `..`, no
   separator, wild or control character, no leading `-`."
  (and (stringp name)
       (< 0 (length name) 256)
       (not (member name '("." "..") :test #'string=))
       (char/= #\- (char name 0))
       (notany (lambda (c)
                 (or (find c *unsafe-skill-name-chars*)
                     (< (char-code c) 32)
                     (= (char-code c) 127)))
               name)))

(defun %unsafe-skill-name (store name)
  (error 'steer-skill-store-error
         :store store
         :name name
         :message "skill name must be one path segment inside the store root"))

(defun %skill-dir (store name)
  "STORE's directory for skill NAME. NAME must be one safe path segment and
   the result must stay under the store root, else STEER-SKILL-STORE-ERROR.
   Namestrings for RELATIVE-TO-P: a CL pathname base never matches
   (cl-stack-pathlib#95)."
  (unless (%safe-skill-name-p name)
    (%unsafe-skill-name store name))
  (let* ((root (skill-store-root store))
         (dir (merge-pathnames (uiop:ensure-directory-pathname name) root)))
    (unless (cl-stack-pathlib:relative-to-p
             (cl-stack-pathlib:normpath (uiop:native-namestring dir))
             (uiop:native-namestring root))
      (%unsafe-skill-name store name))
    dir))

(defun %skill-md (store name)
  (merge-pathnames "SKILL.md" (%skill-dir store name)))

(defun %skill-provenance-file (store name)
  (merge-pathnames ".provenance" (%skill-dir store name)))

(defun %version-md (store name n)
  (merge-pathnames (format nil "SKILL.md.~d" n) (%skill-dir store name)))

(defun %version-provenance-file (store name n)
  (merge-pathnames (format nil "SKILL.md.~d.provenance" n)
                   (%skill-dir store name)))

(defun %provenance-symbol (name keywordp)
  "Unknown symbol in a provenance plist: an existing keyword, else its name.
   Never interns."
  (if keywordp
      (multiple-value-bind (symbol status) (find-symbol name :keyword)
        (if status symbol name))
      name))

(defun %safe-read-provenance (source)
  "One datum from SOURCE (string or stream) by SEXP-PROTOCOL:SAFE-READ-SEXP:
   no evaluation, no interning. Unreadable or refused → NIL."
  (handler-case
      (sexp-protocol:safe-read-sexp source
                                    :unknown-symbol #'%provenance-symbol
                                    :max-depth 64
                                    :eof-error-p nil)
    (error () nil)))

(defun %read-provenance (path)
  (when (probe-file path)
    (with-open-file (s path :direction :input :external-format :utf-8)
      (%safe-read-provenance s))))

(defun %write-text (path text)
  (ensure-directories-exist path)
  (with-open-file (s path :direction :output :if-exists :supersede
                          :if-does-not-exist :create :external-format :utf-8)
    (write-string (or text "") s)
    (unless (and text
                 (plusp (length text))
                 (char= (char text (1- (length text))) #\Newline))
      (terpri s)))
  path)

(defun %write-provenance (path provenance)
  (%write-text path (with-output-to-string (o)
                      (prin1 (or provenance nil) o)
                      (terpri o))))

(defun %write-working-skill (store skill provenance)
  (let ((name (steer-directive-name skill)))
    (%write-text (%skill-md store name) (serialize-skill-markdown skill))
    (%write-provenance (%skill-provenance-file store name) provenance)
    name))

(defun %file-version-count (store name)
  (let ((n 0))
    (loop for i from 1
          while (probe-file (%version-md store name i))
          do (setf n i))
    n))

(defun %signal-unknown-version (store name version)
  (restart-case
      (error 'steer-unknown-version
             :store store
             :name name
             :version version
             :message (format nil "no version ~s for ~s" version name))
    (use-value (value)
      :report "Use a supplied skill or version"
      value)
    (continue ()
      :report "Skip missing version"
      nil)))

(defun %coerce-version-id (version)
  (cond
    ((skill-version-p version) (skill-version-id version))
    ((integerp version) (princ-to-string version))
    (t (string version))))

(defun %file-version-number (version)
  "VERSION as a file store number (decimal digits only), or NIL."
  (let ((id (ignore-errors (%coerce-version-id version))))
    (and (stringp id)
         (< 0 (length id) 10)
         (every #'digit-char-p id)
         (parse-integer id))))

(defun %git-version-id (version)
  "VERSION as a git commit id (4 to 64 hex digits), or NIL."
  (let ((id (ignore-errors (%coerce-version-id version))))
    (and (stringp id)
         (<= 4 (length id) 64)
         (every (lambda (c) (digit-char-p c 16)) id)
         id)))

(defmethod save-skill-version ((store file-skill-store) skill &key provenance)
  (check-type skill steer-directive)
  (let* ((name (%write-working-skill store skill provenance))
         (n (1+ (%file-version-count store name))))
    (uiop:copy-file (%skill-md store name) (%version-md store name n))
    (%write-provenance (%version-provenance-file store name n) provenance)
    (make-skill-version :id (princ-to-string n)
                        :timestamp (get-universal-time)
                        :provenance provenance
                        :name name)))

(defmethod skill-versions ((store file-skill-store) name &key)
  (loop for i from (%file-version-count store name) downto 1
        collect (make-skill-version
                 :id (princ-to-string i)
                 :timestamp (and (probe-file (%version-md store name i))
                                 (file-write-date (%version-md store name i)))
                 :provenance (%read-provenance
                              (%version-provenance-file store name i))
                 :name name)))

(defmethod load-skill-version ((store file-skill-store) name version &key)
  (let* ((n (%file-version-number version))
         (path (%version-md store name (or n 0))))
    (if (and n (probe-file path))
        (load-skill path)
        (%signal-unknown-version store name version))))

(defmethod rollback-skill ((store file-skill-store) name version &key)
  (let ((skill (load-skill-version store name version)))
    (when skill
      (%write-text (%skill-md store name) (serialize-skill-markdown skill))
      (%write-provenance (%skill-provenance-file store name)
                         (let ((n (%file-version-number version)))
                           (and n (%read-provenance
                                   (%version-provenance-file store name n)))))
      (load-skill (%skill-md store name)))))

;;; --- git -------------------------------------------------------------------

(defun %git-relpath (store path)
  (substitute #\/ #\\
              (namestring (enough-namestring path (skill-store-root store)))))

(defun %run-git (store args &key identity)
  "Run git in STORE's root. → (values exit-code stdout stderr)."
  (let* ((argv (append '("git")
                       (when identity
                         '("-c" "user.name=steer-protocol"
                           "-c" "user.email=steer@localhost"
                           "-c" "commit.gpgsign=false"))
                       args))
         (dir (skill-store-root store)))
    (handler-case
        (process-protocol:run argv :backend (%process-backend)
                                   :directory dir
                                   :output :string
                                   :error-output :string)
      (process-protocol:process-error (c)
        (error 'steer-skill-store-error
               :store store
               :message (format nil "cannot run git: ~a" c))))))

(defun %git-ok (store args &key identity)
  (multiple-value-bind (code out err)
      (%run-git store args :identity identity)
    (unless (zerop code)
      (error 'steer-skill-store-error
             :store store
             :message (format nil "git ~{~a~^ ~} failed (~a): ~a"
                              args code
                              (string-trim '(#\Space #\Tab #\Newline) err))))
    (values out err)))

(defun %format-commit-message (skill provenance)
  (with-output-to-string (o)
    (format o "steer: save skill ~a~%" (steer-directive-name skill))
    (when provenance
      (format o "~%")
      (prin1 provenance o)
      (terpri o))))

(defun %parse-commit-provenance (body)
  (let ((start (position #\( body)))
    (and start (%safe-read-provenance (subseq body start)))))

(defun %git-log-records (store relpath)
  (multiple-value-bind (code out err)
      (%run-git store (list "log" "--follow"
                            "--pretty=format:%H%x09%cI%x09%B%x1e"
                            "--" relpath))
    (declare (ignore err))
    (unless (zerop code)
      (return-from %git-log-records nil))
    (let ((records '())
          (rs (string (code-char #x1e))))
      (dolist (chunk (uiop:split-string out :separator (coerce rs 'list)))
        (let ((chunk (string-trim '(#\Newline #\Return #\Space #\Tab) chunk)))
          (when (plusp (length chunk))
            (let ((tab (position #\Tab chunk)))
              (when tab
                (let* ((hash (subseq chunk 0 tab))
                       (rest (subseq chunk (1+ tab)))
                       (tab2 (position #\Tab rest)))
                  (when tab2
                    (push (list hash
                                (subseq rest 0 tab2)
                                (%parse-commit-provenance (subseq rest (1+ tab2))))
                          records))))))))
      (nreverse records))))

(defmethod save-skill-version ((store git-skill-store) skill &key provenance)
  (check-type skill steer-directive)
  (let* ((name (%write-working-skill store skill provenance))
         (md (%skill-md store name))
         (prov (%skill-provenance-file store name))
         (rel-md (%git-relpath store md))
         (rel-prov (%git-relpath store prov)))
    (%git-ok store (list "add" "--" rel-md rel-prov))
    (%git-ok store (list "commit" "--allow-empty" "-m"
                         (%format-commit-message skill provenance))
             :identity t)
    (let ((hash (string-trim '(#\Newline #\Return #\Space #\Tab)
                             (%git-ok store '("rev-parse" "HEAD")))))
      (make-skill-version :id hash
                          :timestamp (get-universal-time)
                          :provenance provenance
                          :name name))))

(defmethod skill-versions ((store git-skill-store) name &key)
  (let ((rel (%git-relpath store (%skill-md store name))))
    (mapcar (lambda (rec)
              (make-skill-version :id (first rec)
                                  :timestamp (second rec)
                                  :provenance (third rec)
                                  :name name))
            (%git-log-records store rel))))

(defmethod load-skill-version ((store git-skill-store) name version &key)
  (let ((id (%git-version-id version))
        (rel (%git-relpath store (%skill-md store name))))
    (unless id
      (return-from load-skill-version
        (%signal-unknown-version store name version)))
    (multiple-value-bind (code out err)
        (%run-git store (list "show" "--end-of-options"
                              (format nil "~a:~a" id rel)))
      (declare (ignore err))
      (if (zerop code)
          (multiple-value-bind (fm body tools frontmatter-p)
              (parse-skill-markdown out)
            (%directive-from-markdown fm body tools frontmatter-p
                                      :kind :skill :default-name name))
          (%signal-unknown-version store name version)))))

(defmethod rollback-skill ((store git-skill-store) name version &key)
  (let* ((id (%git-version-id version))
         (md (%skill-md store name))
         (prov (%skill-provenance-file store name))
         (rel-md (%git-relpath store md))
         (rel-prov (%git-relpath store prov)))
    (unless id
      (return-from rollback-skill
        (%signal-unknown-version store name version)))
    (multiple-value-bind (code out err)
        (%run-git store (list "checkout" "--end-of-options" id "--" rel-md))
      (declare (ignore out err))
      (unless (zerop code)
        (return-from rollback-skill
          (%signal-unknown-version store name version)))
      (%run-git store (list "checkout" "--end-of-options" id "--" rel-prov))
      (load-skill md))))
