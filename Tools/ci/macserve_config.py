"""Shard names and XCTest selectors shared by the macserve configuration readers."""
import re

IPHONE_SHARDS = ("iphone-terminal", "iphone-app", "iphone-3", "step-checks")
UI_SELECTOR = re.compile(r"(Herdr(?:UI|InApp|Font)Tests/\w+)(?:/(\w+)(?:\(\))?)?")
