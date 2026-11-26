/-- What a customer pays: members get a tenth off, and a coupon takes off up to what is left. -/
def price (amount : Int) (member : Bool) (coupon : Int) : Int :=
  let total := if member then amount - amount / 10 else amount
  total - min coupon total
