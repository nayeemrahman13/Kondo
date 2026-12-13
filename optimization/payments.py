"""Offline side-question ablation. No remote optimizer, user data, or shipping weights."""
import math
from statistics import mean, median

# Split by writing template. Positive means merchant confirmation of completed payment.
TRAIN = [
    "Cafe ticket 17. Total $9. Tendered cash $10, change $1.",
    "Museum entry receipt. Paid by card $30. Thank you.",
    "Payment received from Anne, reference 20, annual hosting $70.",
    "Salon invoice. Paid in full via Visa. Total $100.",
    "Rail fare $19. Payment complete. Booking code X10.",
    "Library books purchase. Receipt A17. $20 charged to Amex ending 0188.",
    "Support renewal. Payment succeeded for $61. Processor code C2.",
    "Settled by bank transfer on 4 March. Total received 130 EUR.",
    "Laundry receipt $3.50 paid in cash.",
    "Order complete. We have collected $30 from your debit card.",
    "Registration $90, payment status PAID.",
    "Print shop sale $18, cash received $20, returned $2.",
    "Quote. Laptop $780. Valid until 12 March.",
    "Delivery scheduled. Your card will be charged at dispatch.",
    "Bank statement May. Debit 12 Apr Cafe $8. Closing balance $20.",
    "Returned to original card. Refund processed for $49.",
    "Invoice due April 4. Amount $120 payable by check.",
    "Collection failed. Update your payment method.",
    "Your order has been cancelled, no payment taken.",
    "Shopping cart subtotal $72. Continue to checkout.",
    "Monthly bank activity. Posted debit $20. Merchant Pine Books.",
    "We have preauthorized $300 as a refundable deposit.",
    "Proposal for event tickets $500. Approval required.",
    "Credit note $65 for returned shoes. Refund complete.",
]
VALIDATION = [
    "Dinner bill. Card approved. Received $84 including tip.",
    "Purchase confirmation. Our store has processed your payment of $12.",
    "Taxi journey total $19 settled using wallet credit.",
    "Receipt from Example Designs. Payment captured $133.00.",
    "Invoice 440. Remitted $460, outstanding $0.",
    "Workshop admission. We received your $50 payment yesterday.",
    "Account summary. Grocery store debit $75. Funds available $610.",
    "Flight reservation pending payment. Pay $300 now.",
    "Pro forma invoice. Deposit required $200.",
    "Return confirmation. Reimbursed to card $26.",
    "Tentative booking. No charges until check-in.",
    "Renewal reminder. Your plan will renew for $35.",
]
TEST = [
    "Parking garage exit. Fee 14 USD. Cash accepted 14 USD. Balance zero.",
    "Order 778 shipped. Your Mastercard was debited £62 for these goods.",
    "Subscription billing history. Our records confirm receipt of $11.99 from you.",
    "Tax invoice #77. Total $400. Amount paid $400. Remaining $0.",
    "Transaction approved by terminal 40. Fuel sale $27. Visa.",
    "Payment acknowledgement for course enrollment, 340 EUR received.",
    "Cardholder statement. Balance forward 900. City Parking -14. Balance 886.",
    "Return merchandise authorization. $18 credited back to original tender.",
    "Purchase request approved by manager. Awaiting vendor payment.",
    "Contractor bill. Grand total $320. Net 15. Send funds to account 73.",
    "Payment attempt of $23 declined. Please retry.",
    "Estimate for repair. Estimated parts and labor $240, taxes excluded.",
]


def probability(weights, features):
    return 1 / (1 + math.exp(-sum(a*b for a, b in zip(weights, [1, *features], strict=True))))


def fit(rows):
    weights = [0.0] * (len(rows[0]["features"]) + 1)
    for _ in range(800):
        gradient = [0.0] + [0.02*w for w in weights[1:]]
        for row in rows:
            error = probability(weights, row["features"]) - row["expected"]
            for j, x in enumerate([1, *row["features"]]):
                gradient[j] += error*x/len(rows)
        weights = [w - 0.4*g for w, g in zip(weights, gradient)]
    return weights


def metrics(rows, score, threshold):
    errors = [r for r in rows if (score(r) >= threshold) != r["expected"]]
    return dict(threshold=threshold, count=len(rows), false_positives=sum(not r["expected"] for r in errors),
                false_negatives=sum(r["expected"] for r in errors),
                brier=mean((score(r)-r["expected"])**2 for r in rows))


def experiment(ask, endpoint):
    def collect(examples):
        rows = []
        for i, text in enumerate(examples):
            state = "Document text: " + text
            calls = {n: ask(endpoint, state, n) for n in ([1, 5] if i % 2 else [5, 1])}
            rows.append(dict(expected=i < len(examples)//2, baseline=calls[1]["scores"][0],
                             features=calls[5]["scores"], single_ms=calls[1]["ms"], multi_ms=calls[5]["ms"]))
        return rows

    train, validation = collect(TRAIN), collect(VALIDATION)
    weights = fit(train)
    scores = {"primary": lambda r: r["baseline"], "combined": lambda r: probability(weights, r["features"])}
    def loss(score, t):
        return (sum((score(r) >= t) != r["expected"] for r in validation), abs(t-0.5))
    thresholds = {k: min([i/20 for i in range(1, 20)], key=lambda t: loss(s, t)) for k, s in scores.items()}
    test = collect(TEST)
    return dict(weights=weights, test={k: metrics(test, s, thresholds[k]) for k, s in scores.items()},
                median_ms={k: median(r[k] for r in test) for k in ("single_ms", "multi_ms")},
                observations=dict(train=train, validation=validation, test=test))
