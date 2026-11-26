(define-fun after_member () Int (ite member (- amount (div amount 10)) amount))
(define-fun total () Int (- after_member (ite (< coupon after_member) coupon after_member)))
