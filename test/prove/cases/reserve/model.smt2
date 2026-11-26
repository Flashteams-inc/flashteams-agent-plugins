(define-fun takes () Bool (and (= action "reserve") (<= amount available)))
(define-fun next_available () Int (ite takes (- available amount) (ite (= action "release") (+ available reserved) available)))
(define-fun next_reserved () Int (ite takes (+ reserved amount) (ite (= action "reserve") reserved 0)))
