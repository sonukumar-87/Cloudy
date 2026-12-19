"""Exercise monitor selection without moving a real window."""

from itertools import permutations
from pathlib import Path
import sys
import unittest
from unittest.mock import patch

with patch.object(sys, "path", [str(Path(__file__).resolve().parents[1]), *sys.path]):
    from cloudy_portable.display_target import DIRECTIONAL, directional_index


class DisplayTargetTests(unittest.TestCase):
    center = (0, 0, 1600, 900)

    def test_each_side_with_offsets_portrait_and_negative_origins(self):
        expected = {
            "left_display": (-1080, -280, 1080, 1920),
            "right_display": (1650, 130, 1920, 1080),
            "above_display": (0, -1440, 2560, 1440),
            "below_display": (20, 900, 1280, 1024),
        }
        self.assertEqual(DIRECTIONAL, set(expected))
        for screens in permutations((self.center, *expected.values())):
            for direction, rect in expected.items():
                with self.subTest(direction=direction, screens=screens):
                    index = directional_index(screens, screens.index(self.center), direction)
                    self.assertEqual(index, screens.index(rect))

    def test_gap_before_overlap_then_center_alignment(self):
        near = (1600, 850, 1280, 720)
        far = (1750, -50, 1024, 900)
        self.assertEqual(directional_index([self.center, far, near], 0, "right_display"), 2)
        pairs = [(1600, -600, 1000, 1000), (1600, 400, 1000, 500)]
        self.assertEqual(directional_index([self.center, *pairs], 0, "right_display"), 2)
        pairs = [(1600, 0, 1000, 200), (1600, 350, 1000, 200)]
        self.assertEqual(directional_index([self.center, *pairs], 0, "right_display"), 2)

    def test_no_wrap_corner_or_diagonal(self):
        for candidate in [(-1500, 0, 1500, 900), (1600, 900, 10, 10), (1800, -300, 100, 250)]:
            self.assertIsNone(directional_index([self.center, candidate], 0, "right_display"))
        for direction in DIRECTIONAL:
            self.assertIsNone(directional_index((self.center,), 0, direction))

    def test_equal_best_candidates_stay_ambiguous_unless_a_better_fit_appears(self):
        screens = [self.center, (1600, 0, 500, 200), (1600, 700, 500, 200)]
        self.assertIsNone(directional_index(screens, 0, "right_display"))
        screens.append((1600, 200, 500, 500))
        self.assertEqual(directional_index(screens, 0, "right_display"), 3)

    def test_invalid_geometry_and_mirroring(self):
        for invalid in (self.center, (1, 1, 1600, 900), (1600, 0, 0, 1), (1600, 0, 1, -2),
                        (1600, 0, 500), None, ("1600", 0, 1, 1), (1600, 0, True, 1)):
            self.assertIsNone(directional_index([self.center, invalid], 0, "right_display"))
        for index in (-1, 2, False, 0.0, None):
            self.assertIsNone(directional_index([self.center, (1600, 0, 600, 600)], index, "right_display"))
        for layout in ("left", "next_display", "other_display", [], None):
            self.assertIsNone(directional_index([self.center, (1600, 0, 600, 600)], 0, layout))
