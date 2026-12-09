(defpackage #:asdf-python/tests
  (:use #:cl #:rove)
  (:local-nicknames (#:ap #:asdf-python)))
(in-package #:asdf-python/tests)

(defparameter *fixture-dir*
  (asdf:system-relative-pathname "asdf-python" "tests/fixture/"))

(defun fixture-system (&optional (name "asdf-python-fixture"))
  (or (asdf:find-system name nil)
      (progn (asdf:load-asd (merge-pathnames "asdf-python-fixture.asd" *fixture-dir*))
             (asdf:find-system name))))

(defun req (name &optional (system "asdf-python-fixture"))
  (asdf:find-component (fixture-system system) name))

(defmacro with-env ((var value) &body body)
  (let ((old (gensym)))
    `(let ((,old (uiop:getenv ,var)))
       (setf (uiop:getenv ,var) ,value)
       (unwind-protect (progn ,@body)
         (setf (uiop:getenv ,var) (or ,old ""))))))

(defun fresh-directory (tag)
  (let ((d (merge-pathnames
            (format nil "asdf-python-test-~A-~36R/" tag
                    (random (expt 36 8) (make-random-state t)))
            (uiop:ensure-directory-pathname (uiop:temporary-directory)))))
    (ensure-directories-exist d)
    d))

(defmacro with-fresh-directory ((var tag) &body body)
  `(let ((,var (fresh-directory ,tag)))
     (unwind-protect (progn ,@body)
       (uiop:delete-directory-tree ,var :validate t :if-does-not-exist :ignore))))
