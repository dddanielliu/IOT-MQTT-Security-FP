"""Direction A, setting A3: abnormal client behaviour on the sensor's reading stream.

A2 proves a reading was signed with the sensor's key. If that key is stolen, a forged reading
is still correctly signed. A3 looks at how the stream behaves instead: the real sensor sends
about one reading per second with seq increasing by one. A second source using the same
identity (the attacker next to the real sensor) breaks that pattern.

Checks, run only on readings that already passed the signature and replay checks. Unsigned
junk from other clients is never counted, so it cannot be used to quarantine the sensor.
  rate_anomaly    more than RATE_MAX readings in the last RATE_WINDOW_S seconds
  seq_regression  seq not greater than the last accepted seq (two interleaved counters)
  seq_jump        seq more than MAX_GAP above the last accepted seq

Each violation rejects that reading and counts as a strike. STRIKES strikes within
STRIKE_WINDOW_S seconds quarantine the stream for QUARANTINE_S seconds: every reading is
rejected and the controller keeps its last good value (fail-safe). The monitor cannot tell
which reading came from the attacker, because both carry the same identity, so it
quarantines the whole stream. After quarantine it re-learns the seq baseline from the next reading.
"""
import time
from collections import deque

RATE_WINDOW_S = 5.0
RATE_MAX = 7          # the real sensor sends about 5 in 5 s
MAX_GAP = 5           # tolerate a few lost readings
STRIKE_WINDOW_S = 10.0
STRIKES = 3
QUARANTINE_S = 15.0


class BehaviorMonitor:
    def __init__(self, clock=time.monotonic):
        self.clock = clock
        self.arrivals = deque()
        self.strikes = deque()
        self.last_seq = None
        self.quarantined_until = None

    def _reset(self):
        self.arrivals.clear()
        self.strikes.clear()
        self.last_seq = None
        self.quarantined_until = None

    def check(self, seq):
        """Return (accepted, reason, quarantine_started)."""
        now = self.clock()
        if self.quarantined_until is not None:
            if now < self.quarantined_until:
                return False, "quarantined", False
            self._reset()  # quarantine over: re-learn the baseline from this reading

        self.arrivals.append(now)
        while self.arrivals and now - self.arrivals[0] > RATE_WINDOW_S:
            self.arrivals.popleft()

        reason = None
        if len(self.arrivals) > RATE_MAX:
            reason = "rate_anomaly"
        elif self.last_seq is not None and seq <= self.last_seq:
            reason = "seq_regression"
        elif self.last_seq is not None and seq > self.last_seq + MAX_GAP:
            reason = "seq_jump"

        if reason is None:
            self.last_seq = seq
            return True, "ok", False

        self.strikes.append(now)
        while self.strikes and now - self.strikes[0] > STRIKE_WINDOW_S:
            self.strikes.popleft()
        if len(self.strikes) >= STRIKES:
            self.quarantined_until = now + QUARANTINE_S
            return False, reason, True
        return False, reason, False
