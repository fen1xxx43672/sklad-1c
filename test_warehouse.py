"""Exercise the hosted API against an isolated warehouse."""
import io
import json
import tempfile
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from uuid import uuid4
from unittest.mock import patch

import health_server as server
import warehouse_wsgi as web


class WarehouseAPI(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        db = Path(tmp.name) / "test.sqlite3"
        self.addCleanup(patch.stopall)
        patch.object(server, "DATABASE", db).start()
        patch.object(server, "PASSWORD", "").start()
        server.initialize(db)
        self.code = server.PRODUCTS["P0001"]["barcode"]

    def api(self, path, method="GET", body=None, code="", status=200):
        data = json.dumps(body).encode() if body is not None else b""
        route, _, query = path.partition("?")
        req = web.WSGIRequest(dict(PATH_INFO=route, QUERY_STRING=query,
                                   CONTENT_LENGTH=str(len(data)), HTTP_X_PRODUCT_CODE=code,
                                   **{"wsgi.input": io.BytesIO(data)}))
        getattr(req, "do_" + method)()
        self.assertEqual(int(req.status[:3]), status, req.body)
        return json.loads(req.body)

    def balances(self, expected):
        snapshot = self.api("/warehouse")
        cells = {c["address"]: c["items"] for c in snapshot["cells"]}
        task = self.api("/task")
        self.assertEqual((task["stock"], task["other_stock"]), expected)
        for address, quantity in zip(("A-1-1", "A-1-2"), expected):
            items = self.api("/balance?address=" + address)["items"]
            self.assertEqual(items, cells[address])
            self.assertEqual(sum(i["quantity"] for i in items if i["sku"] == "SKU-0001"), quantity)

    def test_official_scenario(self):
        for operation, expected in [("place", (10, 0)), ("move", (6, 4)), ("pick", (6, 1))]:
            task = self.api("/task/create/" + operation, "POST")
            path = "/task/confirm/" + str(task["id"])
            if operation == "pick":
                for wrong in (server.PRODUCTS["P0002"]["barcode"], "2000000009996"):
                    self.api(path, "POST", code=wrong, status=409)
                    self.balances((6, 4))
            self.assertIn(self.code, task["valid_codes"])
            self.api(path, "POST", code=self.code)
            self.balances(expected)
        self.api("/task/create/overpick", "POST", status=409)
        self.api(path, "POST", code=self.code)
        self.balances((6, 1))
        self.assertEqual(len(self.api("/warehouse")["journal"]), 3)

    def test_tc05(self):
        for operation in ("place", "move"):
            task = self.api("/task/create/" + operation, "POST")
            self.api(f"/task/confirm/{task['id']}", "POST", code=self.code)

        task = self.api("/task/create/pick", "POST")
        path = f"/task/confirm/{task['id']}"
        print("\nTC-05 · Повторное подтверждение отбора 3 ед. из A-1-2")
        print("До отбора: A-1-1 — 6 ед., A-1-2 — 4 ед.")
        self.balances((6, 4))
        for attempt in ("Первое подтверждение", "Повтор того же подтверждения"):
            print(f"\n{attempt}\nPOST {path}  |  Код товара: {self.code}")
            result = self.api(path, "POST", code=self.code)
            journal = self.api("/warehouse")["journal"]
            print(f"HTTP 200  |  A-1-1: {result['stock']} ед.  |  A-1-2: {result['other_stock']} ед.")
            print(f"Записей в журнале: {len(journal)}")
            self.balances((6, 1))
            self.assertEqual(len(journal), 3)

        print("\nTC-05 пройден: повторное списание не произошло.")

    def test_direct_move(self):
        task = self.api("/task/create/place", "POST")
        self.api("/task/confirm/" + str(task["id"]), "POST", code=self.code)
        pending = self.api("/task/create/place", "POST")
        move = dict(source="A-1-1", destination="A-1-2", quantity=4, product_id="P0001",
                    request_id=str(uuid4()), code=self.code)
        for invalid in (dict(quantity=0), dict(quantity=11), dict(source="A-1-2"),
                        dict(source="B-1-1"), dict(destination="A-1-1"), dict(code="unknown")):
            self.api("/move", "POST", move | invalid, status=409)
        with ThreadPoolExecutor(2) as pool:
            replies = list(pool.map(lambda _: self.api("/move", "POST", move), range(2)))
        self.assertEqual(replies[0], replies[1])
        self.api("/move", "POST", move | dict(quantity=2), status=409)
        self.assertEqual(self.api("/task")["id"], pending["id"])
        self.balances((6, 4))
        self.assertEqual(len(self.api("/warehouse")["journal"]), 2)


if __name__ == "__main__":
    unittest.main()
