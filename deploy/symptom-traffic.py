#!/usr/bin/env python3
"""Traffic and comparison of deploy/symptom-check.sh.

  symptom-traffic.py <shop url> <users>                      the requests, results as JSON
  symptom-traffic.py --compare <before> <after> <services>   Markdown; exit 1: symptom still there

Each user does what a customer does: puts 3 products in the cart (the first one twice) and
places the order. The same users, products and order in both versions.
"""
import concurrent.futures
import json
import sys
import time
import urllib.error
import urllib.request

PRODUCTS = ["0PUK6V6EV0", "1YMWWN1N4O", "2ZYFJ3GM2N", "66VCHSJNUP", "6E92ZMYYFZ", "9SIQT8TOJO", "L9ECAV7KIM", "LS4PSXUNUM"]
PERSON = {"email": "larry_sergei@example.com", "userCurrency": "USD",
          "address": {"streetAddress": "1600 Amphitheatre Parkway", "zipCode": "94043", "city": "Mountain View",
                      "state": "CA", "country": "United States"},
          "creditCard": {"creditCardNumber": "4432-8015-6152-0454", "creditCardExpirationMonth": 1,
                         "creditCardExpirationYear": 2039, "creditCardCvv": 672}}
# The alerts' own limits: any steady error share is a symptom, and an order over 1.6 s (p95).
ERROR_LIMIT, SECONDS_LIMIT = 0.02, 1.6


def post(url, body):
    req = urllib.request.Request(url, data=json.dumps(body).encode(), headers={"Content-Type": "application/json"})
    t0 = time.monotonic()
    try:
        with urllib.request.urlopen(req, timeout=30) as r:
            r.read()
            code = r.status
    except urllib.error.HTTPError as e:
        code = e.code
    except OSError:
        code = 0
    return code < 500 and code != 0, time.monotonic() - t0


def customer(url, prefix, n):
    user, items = f"{prefix}-{n}", [PRODUCTS[(n + k) % len(PRODUCTS)] for k in (0, 1, 2, 0)]
    cart = [post(f"{url}/api/cart", {"item": {"productId": p, "quantity": 1 + n % 3}, "userId": user}) for p in items]
    return cart, post(f"{url}/api/checkout", {**PERSON, "userId": user})


def warm_up(url, seconds=180):
    """Until a whole purchase got an answer from every service, or the shop answers at all but
    only with errors for a minute: then the errors are the result."""
    end, answered = time.monotonic() + seconds, None
    while time.monotonic() < end:
        cart, order = customer(url, "warm-up", int(time.monotonic()))
        if all(ok for ok, _ in cart) and order[0]:
            return True
        try:
            with urllib.request.urlopen(f"{url}/api/products", timeout=5) as r:
                answered = answered or (time.monotonic() if r.status == 200 else None)
        except OSError:
            pass
        if answered and time.monotonic() - answered > 60:
            return True
        time.sleep(3)
    return False


def traffic(url, users):
    if not warm_up(url):
        sys.exit("the shop did not start")
    for n in range(10):   # compiled and connected, so the first requests do not count as slow
        customer(url, "warm-up", n)
    with concurrent.futures.ThreadPoolExecutor(4) as pool:
        done = list(pool.map(lambda n: customer(url, "user", n), range(users)))
    p95 = lambda xs: sorted(xs)[max(int(len(xs) * 0.95) - 1, 0)]
    cart, orders = [r for c, _ in done for r in c], [o for _, o in done]
    return {name: {"requests": len(rs), "errors": sum(not ok for ok, _ in rs), "p95": p95([t for _, t in rs])}
            for name, rs in (("POST /api/cart", cart), ("POST /api/checkout", orders))}


def symptom(r):
    return r["errors"] / r["requests"] > ERROR_LIMIT or r["p95"] > SECONDS_LIMIT


def compare(before, after, services):
    was, still = any(map(symptom, before.values())), any(map(symptom, after.values()))
    verdict = ("❌ **The symptom is still there after this change.**" if still and was else
               "❌ **This change brings a symptom that main does not have.**" if still else
               "✅ **The symptom shows on main and is gone with this change.**" if was else
               "⚪ **Not reproduced:** main shows no symptom here either. It may need the cluster's load, limits or "
               "data, so this run says nothing about the fix.")
    cell = lambda r: f"{r['errors'] / r['requests']:.0%} errors, p95 {r['p95'] * 1000:.0f} ms" + (" 🔴" if symptom(r) else "")
    rows = [f"| `{name}` ({before[name]['requests']}) | {cell(before[name])} | {cell(after[name])} |" for name in before]
    return "\n".join([verdict, "", "| Request (count) | main | this change |", "|---|---|---|", *rows, "",
                      f"Built from both versions: {services}. The same traffic, in Docker on the runner, without the cluster."]), still


if __name__ == "__main__":
    if sys.argv[1] == "--compare":
        text, still = compare(*(json.load(open(f, encoding="utf-8")) for f in sys.argv[2:4]), sys.argv[4])
        sys.stdout.reconfigure(encoding="utf-8")
        print(text)
        sys.exit(1 if still else 0)
    print(json.dumps(traffic(sys.argv[1].rstrip("/"), int(sys.argv[2]))))
