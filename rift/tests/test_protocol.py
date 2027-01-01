import json
import unittest

from rift import protocol as p


class GoldenFixtures(unittest.TestCase):
    def test_golden_bytes_are_stable(self):
        for msg, text in p.GOLDEN:
            self.assertEqual(p.encode(msg), text)
            self.assertEqual(p.decode(text), msg)

    def test_fixture_json_is_canonical(self):
        for msg, text in p.GOLDEN:
            self.assertEqual(json.dumps(json.loads(text), separators=(",", ":"), ensure_ascii=False), text)


class EnvelopeValidation(unittest.TestCase):
    def test_rejects_frames_without_known_type(self):
        for bad in ("not json", "[]", '{"type":"nope"}', '{"type":42}'):
            with self.assertRaises(p.ProtocolError, msg=bad):
                p.decode(bad)

    def test_rpc_needs_strings_and_known_action(self):
        with self.assertRaises(p.ProtocolError):
            p.decode('{"type":"rpc","req_id":"r","target_device_id":"t","action":"delete.everything","payload":{}}')
        with self.assertRaises(p.ProtocolError):
            p.decode('{"type":"rpc","req_id":"","target_device_id":"t","action":"chat.send","payload":{}}')
        with self.assertRaises(p.ProtocolError):
            p.decode('{"type":"rpc","req_id":"r","target_device_id":"t","action":"chat.send","payload":[]}')
        self.assertEqual(p.rpc("t", "nope") if False else None, None)
        with self.assertRaises(p.ProtocolError):
            p.rpc("t", "nope")

    def test_failed_result_needs_known_code(self):
        with self.assertRaises(p.ProtocolError):
            p.decode('{"type":"rpc_result","req_id":"r","ok":false,"error":{"code":"whatever"}}')
        ok = p.rpc_result_err("r", p.ERR_TARGET_OFFLINE, "gone")
        self.assertTrue(ok["error"]["retryable"])
        fatal = p.rpc_result_err("r", p.ERR_TOKEN_INVALID)
        self.assertFalse(fatal["error"]["retryable"])

    def test_frame_cap(self):
        small = p.event(None, "chat.delta", {"text": "x" * 1000})
        p.encode(small)
        big = p.event(None, "chat.delta", {"text": "x" * p.MAX_FRAME_BYTES})
        with self.assertRaises(p.FrameTooLarge):
            p.encode(big)
        with self.assertRaises(p.FrameTooLarge):
            p.decode(json.dumps(big))


class Limits(unittest.TestCase):
    def test_rate_limiter_allows_sixty_per_rolling_second(self):
        limiter = p.RateLimiter()
        self.assertTrue(all(limiter.allow(now=0.0) for _ in range(60)))
        self.assertFalse(limiter.allow(now=0.5))
        self.assertTrue(limiter.allow(now=1.01))

    def test_reconnect_backoff_matches_observed_formula(self):
        self.assertEqual(p.reconnect_delay(0), 1.5)
        self.assertEqual(p.reconnect_delay(1), 3.0)
        self.assertEqual(p.reconnect_delay(3), 12.0)
        self.assertEqual(p.reconnect_delay(10), 30.0)


class ResumeExactlyOnce(unittest.TestCase):
    def test_a_key_is_claimed_once_and_its_result_is_replayed(self):
        store = p.IdempotencyStore()
        key = p.idempotency_key("run-7", 3)
        self.assertTrue(store.claim(key))
        self.assertFalse(store.claim(key))
        self.assertIsNone(store.result(key))
        store.complete(key, {"turn": "done"})
        self.assertFalse(store.claim(key))
        self.assertEqual(store.result(key), {"turn": "done"})

    def test_distinct_units_do_not_collide(self):
        store = p.IdempotencyStore()
        self.assertTrue(store.claim(p.idempotency_key("run-7", 1)))
        self.assertTrue(store.claim(p.idempotency_key("run-7", 2)))
        self.assertTrue(store.claim(p.idempotency_key("run-8", 1)))


if __name__ == "__main__":
    unittest.main()
