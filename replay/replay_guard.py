def is_fresh(timestamp, now):
    return now-30<=timestamp<=now+30

def checkmessage(timestamp, nonce, now, seen):
    if not is_fresh(timestamp, now):
        return "Out of Window"
    if nonce in seen:
        return "Duplicate"

    seen.add(nonce)
    return "Accepted"
