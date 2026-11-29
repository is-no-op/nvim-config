#!/bin/bash
# Create the practice project for the real-session smoke test (see tests/manual-smoke.md).
# A small stdlib-only Python package with one failing test and three tasks, sized so a real
# nvim-local session crosses Context Guard's 8k / 10k / 12k thresholds. bash 3.2 compatible.
#
#   local-ai/tests/make-smoke-repo.sh [target-dir]      default: ~/nvim-local-smoke
#   local-ai/tests/make-smoke-repo.sh --force [dir]     replace an existing practice project
set -eu
FORCE=0
if [ "${1:-}" = "--force" ]; then FORCE=1; shift; fi
DEST="${1:-$HOME/nvim-local-smoke}"
case "$DEST" in /*) ;; *) DEST="$PWD/$DEST" ;; esac

if [ -e "$DEST" ]; then
  if [ "$FORCE" -ne 1 ]; then
    echo "make-smoke-repo: $DEST already exists (use --force to replace it)" >&2
    exit 1
  fi
  # Only ever delete a practice project this script made.
  if [ ! -f "$DEST/.nvim-local-smoke" ]; then
    echo "make-smoke-repo: refusing to delete $DEST: it is not a practice project made by this script" >&2
    exit 1
  fi
  rm -rf "$DEST"
fi
mkdir -p "$DEST/inventory" "$DEST/tests"
cd "$DEST"
touch .nvim-local-smoke

cat > TASK.md <<'EOF'
# Task: inventory tool improvements

Work through these in order. Run the tests with `python3 -m unittest -v`.

1. **Fix the negative-stock bug.** `Inventory.remove()` lets quantity go below zero.
   It must raise `InsufficientStock` instead. `test_remove_more_than_stock_raises` fails today.
2. **Add total stock value.** Add `Inventory.total_value()` (sum of quantity x unit_price, rounded
   to 2 decimals) and show it as a `Total value: <amount>` footer line in `render_table()`.
   Add tests for both.
3. **Make CSV export safe.** `to_csv()` breaks when an item name contains a comma or a quote.
   Use the `csv` module so names are quoted correctly, and add a test with `Bolt, M6 "zinc"`.
EOF

cat > inventory/__init__.py <<'EOF'
"""Small in-memory inventory used for the nvim-local smoke test."""
from .models import Item, InvalidItem
from .store import Inventory, InsufficientStock, UnknownItem
from .report import render_table, to_csv

__all__ = ["Item", "InvalidItem", "Inventory", "InsufficientStock", "UnknownItem", "render_table", "to_csv"]
EOF

cat > inventory/models.py <<'EOF'
"""Item model and validation."""
from dataclasses import dataclass, field
from typing import List

MAX_NAME_LENGTH = 80
MAX_UNIT_PRICE = 100_000.0
VALID_CATEGORIES = ("hardware", "electrical", "plumbing", "paint", "garden", "tools", "misc")


class InvalidItem(ValueError):
    """Raised when an item fails validation."""


@dataclass
class Item:
    """One stock-keeping unit.

    sku:        unique code, upper-case letters, digits and dashes, e.g. "BLT-M6-40"
    name:       human-readable name shown in reports
    category:   one of VALID_CATEGORIES
    quantity:   units on hand, never negative
    unit_price: price per unit in dollars
    reorder_at: when quantity drops to this level or below, the item is "low stock"
    tags:       free-form labels used for filtering
    """

    sku: str
    name: str
    category: str = "misc"
    quantity: int = 0
    unit_price: float = 0.0
    reorder_at: int = 0
    tags: List[str] = field(default_factory=list)

    def __post_init__(self):
        self.sku = self.sku.strip().upper()
        self.name = self.name.strip()
        self.category = self.category.strip().lower()
        validate(self)

    @property
    def value(self) -> float:
        """Stock value of this item (quantity x unit_price)."""
        return self.quantity * self.unit_price

    @property
    def low_stock(self) -> bool:
        return self.quantity <= self.reorder_at

    def has_tag(self, tag: str) -> bool:
        return tag.strip().lower() in (t.lower() for t in self.tags)


def validate(item: "Item") -> None:
    """Raise InvalidItem if any field is out of range."""
    problems = []
    if not item.sku:
        problems.append("sku is empty")
    elif not all(c.isalnum() or c == "-" for c in item.sku):
        problems.append(f"sku {item.sku!r} may only contain letters, digits and dashes")
    if not item.name:
        problems.append("name is empty")
    elif len(item.name) > MAX_NAME_LENGTH:
        problems.append(f"name is longer than {MAX_NAME_LENGTH} characters")
    if item.category not in VALID_CATEGORIES:
        problems.append(f"category {item.category!r} is not one of {', '.join(VALID_CATEGORIES)}")
    if not isinstance(item.quantity, int) or isinstance(item.quantity, bool):
        problems.append("quantity must be an integer")
    elif item.quantity < 0:
        problems.append("quantity cannot be negative")
    if item.unit_price < 0 or item.unit_price > MAX_UNIT_PRICE:
        problems.append(f"unit_price must be between 0 and {MAX_UNIT_PRICE}")
    if item.reorder_at < 0:
        problems.append("reorder_at cannot be negative")
    if problems:
        raise InvalidItem(f"{item.sku or '<no sku>'}: " + "; ".join(problems))
EOF

cat > inventory/store.py <<'EOF'
"""The Inventory: add, remove, restock and query items."""
from typing import Dict, Iterable, List, Optional

from .models import Item, InvalidItem


class UnknownItem(KeyError):
    """Raised when a SKU is not in the inventory."""


class InsufficientStock(ValueError):
    """Raised when removing more units than are on hand."""


class Inventory:
    """An in-memory collection of items keyed by SKU.

    Every change is recorded in `history` as (action, sku, delta) so a report can show what
    happened during a session.
    """

    def __init__(self, items: Optional[Iterable[Item]] = None):
        self._items: Dict[str, Item] = {}
        self.history: List[tuple] = []
        for item in items or []:
            self.add(item)

    # ---- queries -------------------------------------------------------------------------
    def __len__(self) -> int:
        return len(self._items)

    def __contains__(self, sku: str) -> bool:
        return sku.strip().upper() in self._items

    def get(self, sku: str) -> Item:
        key = sku.strip().upper()
        if key not in self._items:
            raise UnknownItem(key)
        return self._items[key]

    def items(self) -> List[Item]:
        """All items sorted by SKU."""
        return [self._items[k] for k in sorted(self._items)]

    def by_category(self, category: str) -> List[Item]:
        wanted = category.strip().lower()
        return [i for i in self.items() if i.category == wanted]

    def with_tag(self, tag: str) -> List[Item]:
        return [i for i in self.items() if i.has_tag(tag)]

    def low_stock(self) -> List[Item]:
        """Items at or below their reorder level, lowest stock first."""
        return sorted((i for i in self._items.values() if i.low_stock), key=lambda i: (i.quantity, i.sku))

    # ---- changes -------------------------------------------------------------------------
    def add(self, item: Item) -> None:
        if item.sku in self._items:
            raise InvalidItem(f"{item.sku}: already in inventory")
        self._items[item.sku] = item
        self.history.append(("add", item.sku, item.quantity))

    def restock(self, sku: str, units: int) -> int:
        """Add units; returns the new quantity."""
        if units <= 0:
            raise ValueError("units must be positive")
        item = self.get(sku)
        item.quantity += units
        self.history.append(("restock", item.sku, units))
        return item.quantity

    def remove(self, sku: str, units: int) -> int:
        """Take units out of stock; returns the new quantity."""
        if units <= 0:
            raise ValueError("units must be positive")
        item = self.get(sku)
        # BUG (task 1): nothing stops quantity going negative.
        item.quantity -= units
        self.history.append(("remove", item.sku, -units))
        return item.quantity

    def delete(self, sku: str) -> Item:
        item = self.get(sku)
        del self._items[item.sku]
        self.history.append(("delete", item.sku, -item.quantity))
        return item

    def reprice(self, sku: str, unit_price: float) -> None:
        item = self.get(sku)
        old = item.unit_price
        item.unit_price = unit_price
        try:
            from .models import validate

            validate(item)
        except InvalidItem:
            item.unit_price = old
            raise
        self.history.append(("reprice", item.sku, 0))
EOF

cat > inventory/report.py <<'EOF'
"""Text and CSV reports."""
from typing import List

from .store import Inventory

COLUMNS = [("SKU", 12), ("Name", 28), ("Category", 11), ("Qty", 5), ("Price", 9), ("Value", 10)]


def _row(values: List[str]) -> str:
    cells = []
    for (title, width), value in zip(COLUMNS, values):
        text = str(value)
        if len(text) > width:
            text = text[: width - 1] + "~"
        cells.append(text.rjust(width) if title in ("Qty", "Price", "Value") else text.ljust(width))
    return " | ".join(cells).rstrip()


def render_table(inventory: Inventory, low_stock_only: bool = False) -> str:
    """A fixed-width table of items, with a LOW marker on items at or below their reorder level."""
    items = inventory.low_stock() if low_stock_only else inventory.items()
    lines = [_row([t for t, _ in COLUMNS]), "-+-".join("-" * w for _, w in COLUMNS)]
    for item in items:
        name = item.name + (" (LOW)" if item.low_stock else "")
        lines.append(
            _row([item.sku, name, item.category, item.quantity, f"{item.unit_price:.2f}", f"{item.value:.2f}"])
        )
    lines.append(f"{len(items)} item(s)")
    return "\n".join(lines)


def to_csv(inventory: Inventory) -> str:
    """CSV with a header row. BUG (task 3): names with commas or quotes break the format."""
    out = ["sku,name,category,quantity,unit_price"]
    for item in inventory.items():
        out.append(f"{item.sku},{item.name},{item.category},{item.quantity},{item.unit_price:.2f}")
    return "\n".join(out) + "\n"
EOF

cat > tests/__init__.py <<'EOF'
EOF

cat > tests/test_store.py <<'EOF'
import unittest

from inventory import Inventory, InsufficientStock, InvalidItem, Item, UnknownItem, render_table, to_csv


def sample() -> Inventory:
    return Inventory(
        [
            Item("BLT-M6-40", "Bolt M6 x 40", "hardware", quantity=120, unit_price=0.18, reorder_at=50),
            Item("PNT-WHT-1L", "White paint 1L", "paint", quantity=8, unit_price=14.5, reorder_at=10, tags=["indoor"]),
            Item("HSE-15M", "Garden hose 15m", "garden", quantity=4, unit_price=22.0, reorder_at=2),
        ]
    )


class ItemTests(unittest.TestCase):
    def test_normalises_fields(self):
        item = Item(" blt-1 ", "  Bolt ", "HARDWARE")
        self.assertEqual((item.sku, item.name, item.category), ("BLT-1", "Bolt", "hardware"))

    def test_rejects_bad_category(self):
        with self.assertRaises(InvalidItem):
            Item("X-1", "Thing", "food")

    def test_rejects_negative_quantity(self):
        with self.assertRaises(InvalidItem):
            Item("X-1", "Thing", quantity=-1)


class InventoryTests(unittest.TestCase):
    def test_low_stock_sorted_by_quantity(self):
        self.assertEqual([i.sku for i in sample().low_stock()], ["PNT-WHT-1L"])

    def test_restock_and_remove(self):
        inv = sample()
        self.assertEqual(inv.restock("hse-15m", 6), 10)
        self.assertEqual(inv.remove("HSE-15M", 3), 7)

    def test_unknown_sku(self):
        with self.assertRaises(UnknownItem):
            sample().remove("NOPE", 1)

    def test_remove_more_than_stock_raises(self):
        inv = sample()
        with self.assertRaises(InsufficientStock):
            inv.remove("HSE-15M", 5)
        self.assertEqual(inv.get("HSE-15M").quantity, 4)


class ReportTests(unittest.TestCase):
    def test_table_marks_low_stock(self):
        self.assertIn("White paint 1L (LOW)", render_table(sample()))

    def test_csv_header(self):
        self.assertTrue(to_csv(sample()).startswith("sku,name,category,quantity,unit_price\n"))


if __name__ == "__main__":
    unittest.main()
EOF

git init -q
git checkout -q -b feat/inventory-improvements
git add -A
git -c user.email=smoke@example.invalid -c user.name=smoke commit -qm "Practice project for the nvim-local smoke test"
# Opt in to Context Guard's test run at each handoff (untracked, like the rest of .ai/).
mkdir -p .ai
printf '%s\n' '# Run by Context Guard at each handoff; the result goes into the plan'"'"'s Facts line.' 'python3 -m unittest -q' > .ai/test-command
echo "Practice project ready: $DEST (branch feat/inventory-improvements)"
echo "Baseline: 1 failing test (task 1) - check with: (cd \"$DEST\" && python3 -m unittest -q)"
