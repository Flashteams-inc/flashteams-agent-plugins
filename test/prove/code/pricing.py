"""The code under test for the prove examples: small, real, and run by the tests."""


def price(amount, member, coupon):
    """What a customer pays: members get a tenth off, and a coupon takes off up to what is left."""
    total = amount - amount // 10 if member else amount
    return total - min(coupon, total)


def price_with_bug(amount, member, coupon):
    """The same, but the coupon is not capped, so a large one makes the price negative."""
    total = amount - amount // 10 if member else amount
    return total - coupon


class Credits:
    """An organization's credits: added, spent, never below zero."""

    def __init__(self):
        self.balance = 0

    def act(self, action, amount):
        if action == "add":
            self.balance += amount
        elif action == "spend" and amount <= self.balance:
            self.balance -= amount


class CreditsWithBug(Credits):
    """Spending exactly 250 skips the check."""

    def act(self, action, amount):
        if action == "spend" and amount == 250:
            self.balance -= amount
        else:
            super().act(action, amount)


class Reserve:
    """Credits set aside for a job, then released back or used up."""

    def __init__(self):
        self.available, self.reserved = 100, 0

    def act(self, action, amount):
        if action == "reserve" and amount <= self.available:
            self.available -= amount
            self.reserved += amount
        elif action == "release":
            self.available += self.reserved
            self.reserved = 0
        elif action == "use":
            self.reserved = 0
