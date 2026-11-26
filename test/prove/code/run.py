"""The runner for the prove examples: one line of JSON in, one line out, from the real code."""
import json
import sys

import pricing

what = sys.argv[1]
for line in sys.stdin:
    given = json.loads(line)
    if what in ("price", "price_with_bug"):
        print(json.dumps({"total": getattr(pricing, what)(given["amount"], given["member"], given["coupon"])}))
        continue
    thing = getattr(pricing, what)()
    watch = sorted(vars(thing))
    states = []
    start = {name: getattr(thing, name) for name in watch}
    for action in given["actions"]:
        thing.act(action["action"], action["amount"])
        states.append({name: getattr(thing, name) for name in watch})
    print(json.dumps({"start": start, "states": states}))
