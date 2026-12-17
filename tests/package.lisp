(defpackage #:steer-protocol/tests
  (:use #:cl #:rove))

(in-package #:steer-protocol/tests)

(defun scratch-root ()
  "tests/scratch/ in the source tree: every file a test writes lives here."
  (let ((dir (asdf:system-relative-pathname "steer-protocol" "tests/scratch/")))
    (ensure-directories-exist dir)
    dir))
