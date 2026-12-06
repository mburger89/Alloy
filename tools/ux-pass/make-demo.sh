#!/bin/sh
# Creates a small throwaway git project for a hands-on pass. Usage: make-demo.sh DIR (DIR must not exist).
set -e
[ -n "$1" ] && [ ! -e "$1" ] || { echo "usage: make-demo.sh NEW_DIR"; exit 1; }
mkdir -p "$1/inventory" "$1/tests" && cd "$1"
: > inventory/__init__.py
cat > inventory/store.py <<'PY'
"""A tiny in-memory inventory used by the demo CLI."""
from dataclasses import dataclass, field


@dataclass
class Item:
    sku: str
    name: str
    qty: int = 0
    price_cents: int = 0


@dataclass
class Store:
    items: dict[str, Item] = field(default_factory=dict)

    def add(self, item: Item) -> None:
        if item.sku in self.items:
            raise ValueError(f"duplicate sku {item.sku}")
        self.items[item.sku] = item

    def restock(self, sku: str, qty: int) -> Item:
        item = self.items[sku]
        item.qty += qty
        return item

    def total_value(self) -> int:
        return sum(i.qty * i.price_cents for i in self.items.values())
PY
cat > inventory/cli.py <<'PY'
import sys

from .store import Item, Store


def main(argv: list[str]) -> int:
    store = Store()
    store.add(Item("A1", "Widget", 3, 250))
    store.add(Item("B2", "Gadget", 1, 1999))
    print(f"total: {store.total_value() / 100:.2f}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
PY
cat > tests/test_store.py <<'PY'
from inventory.store import Item, Store


def test_total():
    s = Store()
    s.add(Item("A", "a", 2, 100))
    assert s.total_value() == 200
PY
printf '# Inventory demo\n\nA toy inventory CLI.\n\n- Run: `python -m inventory.cli`\n- Test: `pytest`\n\n| sku | name |\n|---|---|\n| A1 | Widget |\n' > README.md
printf '__pycache__/\n' > .gitignore
git init -q && git add -A && git -c user.name=demo -c user.email=demo@example.invalid commit -qm initial
echo "demo project: $(pwd)"
