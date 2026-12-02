import struct
import unittest

from audit_mp4_startup import boxes, matched_prefix, merge_ranges


class StartupAuditTest(unittest.TestCase):
    def test_boxes_include_half_open_offsets(self):
        data = struct.pack('>I4s', 12, b'ftyp') + b'0000'
        data += struct.pack('>I4s', 8, b'moov')
        self.assertEqual(boxes(data), [
            dict(type='ftyp', offset=0, length=12, endExclusive=12),
            dict(type='moov', offset=12, length=8, endExclusive=20)])

    def test_extended_box_size(self):
        data = struct.pack('>I4sQ', 1, b'mdat', 20) + b'0000'
        self.assertEqual(boxes(data)[0]['endExclusive'], 20)

    def test_zero_box_runs_to_eof(self):
        data = struct.pack('>I4s', 0, b'mdat') + b'0000'
        self.assertEqual(boxes(data)[0]['length'], len(data))

    def test_truncated_and_invalid_boxes_rejected(self):
        for data in [b'123', struct.pack('>I4s', 1, b'mdat'),
                     struct.pack('>I4s', 99, b'mdat'),
                     struct.pack('>I4s', 4, b'mdat')]:
            with self.subTest(data=data), self.assertRaises(ValueError):
                boxes(data)

    def test_ranges_do_not_fill_gaps(self):
        self.assertEqual(merge_ranges([(20, 30), (0, 4), (3, 6), (30, 40)]),
                         [[0, 6], [20, 40]])

    def test_invalid_ranges_rejected(self):
        for span in [(-1, 3), (2, 2), (3, 2)]:
            with self.subTest(span=span), self.assertRaises(ValueError):
                merge_ranges([span])

    def test_decode_hash_mismatch_stops_matching(self):
        self.assertEqual(matched_prefix(['a', 'wrong', 'c'], ['a', 'b', 'c']), 1)
        self.assertEqual(matched_prefix(['wrong'], ['a']), 0)
        self.assertEqual(matched_prefix([], ['a']), 0)

    def test_truncated_but_valid_frames_count_without_inventing_missing_frames(self):
        self.assertEqual(matched_prefix(['a', 'b'], ['a', 'b', 'c']), 2)


if __name__ == '__main__':
    unittest.main()
