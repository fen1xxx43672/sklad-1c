"""Local server for the first warehouse scenario."""
import base64
import csv
import hmac
import os
import json
import sqlite3
from uuid import UUID
from contextlib import closing
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlsplit

DATABASE = Path(os.environ.get("WAREHOUSE_DB_PATH", Path(__file__).with_name("warehouse.sqlite3")))
PASSWORD = os.environ.get("WAREHOUSE_PASSWORD", "")
ADDRESS = "А-1-1"
DESTINATION = "А-1-2"
PRODUCT_CODE = "WAREHOUSE-DEMO-001"
PICK_OPERATIONS = {"pick", "overpick"}
OPERATIONS = {
    "place": ("Разместить 10 ед. в А-1-1", None, ADDRESS, 10),
    "move": ("Переместить 4 ед. из А-1-1 в А-1-2", ADDRESS, DESTINATION, 4),
    "pick": ("Отобрать 3 ед. из А-1-2", DESTINATION, None, 3),
    "overpick": ("Отобрать 2 ед. из А-1-2", DESTINATION, None, 2),
}

def read_dataset(name):
    with (Path(__file__).with_name("data") / f"{name}.csv").open(
        encoding="utf-8-sig", newline=""
    ) as source:
        return list(csv.DictReader(source))


LOCATIONS = read_dataset("locations")
PRODUCTS = {row["product_id"]: row for row in read_dataset("products")}
STARTING_INVENTORY = read_dataset("inventory_initial")


def warehouse_snapshot(database, address=None):
    with closing(sqlite3.connect(database)) as connection, connection:
        connection.execute("BEGIN")
        inventory = {row["location_id"]: [] for row in LOCATIONS}
        for location, product, quantity in connection.execute(
            "SELECT address, product_id, quantity FROM inventory WHERE quantity > 0 ORDER BY product_id"
        ):
            inventory[location].append({
                "product_id": product, "product": PRODUCTS[product]["product_name"],
                "sku": PRODUCTS[product]["sku"], "quantity": quantity,
            })

        if address is not None:
            normalized = address.upper().replace("А", "A").replace("В", "B")
            if normalized not in inventory:
                return None
            return {"address": normalized, "items": inventory[normalized]}

        journal = [
            {"id": task_id, "kind": operation, "time": time, "operation": title or OPERATIONS[operation][0], "source": source,
             "destination": destination, "quantity": quantity}
            for task_id, time, operation, source, destination, quantity, title in connection.execute(
                """SELECT j.task_id, j.recorded_at, j.operation, j.source, j.destination, j.quantity, d.title
                   FROM journal j LEFT JOIN task_details d ON d.task_id = j.task_id
                   ORDER BY j.task_id DESC LIMIT 50"""
            )
        ]
        return {"cells": [
            {"address": row["location_id"], "zone": row["zone"], "capacity": int(row["capacity_units"]),
             "items": inventory[row["location_id"]]}
            for row in LOCATIONS
        ], "journal": journal, "products": [
            {"id": key, "name": row["product_name"], "sku": row["sku"], "barcode": row["barcode"]}
            for key, row in PRODUCTS.items()
        ]}


def initialize(database):
    with closing(sqlite3.connect(database)) as connection, connection:
        connection.executescript("""
            CREATE TABLE IF NOT EXISTS placement (
                id INTEGER PRIMARY KEY CHECK (id = 1),
                completed INTEGER NOT NULL DEFAULT 0 CHECK (completed IN (0, 1))
            );
            CREATE TABLE IF NOT EXISTS stock (
                address TEXT PRIMARY KEY,
                quantity INTEGER NOT NULL CHECK (quantity >= 0)
            );
            CREATE TABLE IF NOT EXISTS tasks (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                operation TEXT NOT NULL,
                completed INTEGER NOT NULL DEFAULT 0 CHECK (completed IN (0, 1))
            );
            CREATE TABLE IF NOT EXISTS journal (
                task_id INTEGER PRIMARY KEY,
                operation TEXT NOT NULL,
                source TEXT,
                destination TEXT,
                quantity INTEGER NOT NULL,
                recorded_at TEXT NOT NULL DEFAULT (datetime('now', 'localtime'))
            );
            INSERT INTO tasks (id, operation, completed)
            SELECT 1, 'place', completed FROM placement WHERE id = 1
            ON CONFLICT(id) DO NOTHING;
        """)

        connection.execute("BEGIN IMMEDIATE")
        connection.execute("""CREATE TABLE IF NOT EXISTS task_details (
            task_id INTEGER PRIMARY KEY, product_id TEXT NOT NULL, source TEXT,
            destination TEXT, quantity INTEGER NOT NULL, title TEXT NOT NULL
        )""")
        connection.execute("""CREATE TABLE IF NOT EXISTS mobile_moves (
            request_id TEXT PRIMARY KEY, task_id INTEGER UNIQUE NOT NULL
        )""")
        connection.execute("CREATE TABLE IF NOT EXISTS move_label_stage (task_id INTEGER PRIMARY KEY)")
        exists = connection.execute(
            "SELECT 1 FROM sqlite_master WHERE type='table' AND name='inventory'"
        ).fetchone()
        if not exists:
            connection.execute("""CREATE TABLE inventory (
                address TEXT NOT NULL, product_id TEXT NOT NULL,
                quantity INTEGER NOT NULL CHECK(quantity >= 0),
                PRIMARY KEY(address, product_id)
            )""")
            for row in STARTING_INVENTORY:
                credit(connection, row["location_id"], row["product_id"], int(row["quantity"]))
            for address, quantity in connection.execute("SELECT address, quantity FROM stock"):
                credit(connection, normalize(address), "P0001", quantity)


def normalize(address):
    return address.strip().upper().replace("А", "A").replace("В", "B") if isinstance(address, str) else None


def credit(connection, address, product, quantity):
    connection.execute("""INSERT INTO inventory VALUES (?, ?, ?)
        ON CONFLICT(address, product_id) DO UPDATE SET quantity = quantity + excluded.quantity
    """, (address, product, quantity))


def task_details(connection, task):
    details = connection.execute(
        "SELECT product_id, source, destination, quantity, title FROM task_details WHERE task_id=?", (task[0],)
    ).fetchone()
    if details:
        return details
    title, source, destination, quantity = OPERATIONS[task[1]]
    return "P0001", normalize(source), normalize(destination), quantity, title


def validate_task(operation, payload):
    if operation not in {"place", "move", "pick"} or not isinstance(payload, dict):
        raise ValueError("Выбери тип операции.")
    product = payload.get("product_id")
    quantity = payload.get("quantity")
    source = normalize(payload.get("source")) if operation != "place" else None
    destination = normalize(payload.get("destination")) if operation != "pick" else None
    addresses = {row["location_id"] for row in LOCATIONS}
    if not isinstance(product, str) or product not in PRODUCTS:
        raise ValueError("Выбери товар из каталога.")
    if type(quantity) is not int or not 1 <= quantity <= 1_000_000:
        raise ValueError("Введи целое количество от 1 до 1 000 000.")
    if (operation != "place" and source not in addresses) or (operation != "pick" and destination not in addresses):
        raise ValueError("Выбери адреса ячеек.")
    if source == destination:
        raise ValueError("Для перемещения нужны разные ячейки.")
    name = PRODUCTS[product]["product_name"]
    title = {"place": f"Размещение · {name}", "move": f"Перемещение · {name}", "pick": f"Отбор · {name}"}[operation]
    return product, source, destination, quantity, title


def task_status(database, action=None, operation=None, task_id=None, code=None, payload=None, cell_code=None):
    with closing(sqlite3.connect(database)) as connection, connection:
        connection.execute("BEGIN IMMEDIATE" if action else "BEGIN")
        task = connection.execute(
            "SELECT id, operation, completed FROM tasks WHERE id NOT IN (SELECT task_id FROM mobile_moves) ORDER BY id DESC LIMIT 1"
        ).fetchone()
        error = None
        if action == "create":
            if task and not task[2]:
                error = "Сначала заверши текущее задание."
            else:
                details = None
                source = None
                try:
                    details = validate_task(operation, payload) if payload is not None else None
                except ValueError as exc:
                    error = str(exc)
                if details:
                    product, source, _, quantity, _ = details
                elif not error:
                    _, source, _, quantity = OPERATIONS[operation]
                    product, source = "P0001", normalize(source)
                if not error and source:
                    row = connection.execute(
                        "SELECT quantity FROM inventory WHERE address=? AND product_id=?",
                        (source, product),
                    ).fetchone()
                    available = row[0] if row else 0
                    if available < quantity:
                        error = f"В ячейке {source} доступно {available} ед. этого товара. Запрошено: {quantity}."
                if not error:
                    cursor = connection.execute("INSERT INTO tasks (operation) VALUES (?)", (operation,))
                    task = (cursor.lastrowid, operation, 0)
                    if details:
                        connection.execute("INSERT INTO task_details VALUES (?, ?, ?, ?, ?, ?)", (task[0], *details))
        elif action == "labels":
            if task and task[0] == task_id and task[1] == "move" and not task[2]:
                connection.execute("INSERT OR IGNORE INTO move_label_stage VALUES (?)", (task_id,))
            else:
                error = "Перемещение уже недоступно."
        elif action == "confirm":
            requested = connection.execute(
                "SELECT id, operation, completed FROM tasks WHERE id = ?", (task_id,)
            ).fetchone()
            if requested is None:
                error = "Задание не найдено."
            elif not requested[2]:
                product, source, destination, quantity, _ = task_details(connection, requested)
                barcode = PRODUCTS[product]["barcode"]
                if cell_code and normalize(cell_code) != (destination or source):
                    error = "QR ячейки не совпадает с адресом задания."
                if (code or requested[1] in PICK_OPERATIONS) and code != barcode and not (product == "P0001" and code == PRODUCT_CODE):
                    known = code == PRODUCT_CODE or any(row["barcode"] == code for row in PRODUCTS.values())
                    error = "Код другого товара." if known else "Код не найден."
                if source and not error:
                    debit = connection.execute(
                        "UPDATE inventory SET quantity=quantity-? WHERE address=? AND product_id=? AND quantity>=?",
                        (quantity, source, product, quantity),
                    )
                    if not debit.rowcount:
                        error = "Недостаточно этого товара в исходной ячейке."
                        connection.execute("DELETE FROM task_details WHERE task_id=?", (task_id,))
                        connection.execute("DELETE FROM tasks WHERE id=? AND completed=0", (task_id,))
                        task = connection.execute(
                            "SELECT id, operation, completed FROM tasks WHERE id NOT IN (SELECT task_id FROM mobile_moves) ORDER BY id DESC LIMIT 1"
                        ).fetchone()
                if not error:
                    if destination:
                        credit(connection, destination, product, quantity)
                    connection.execute("UPDATE tasks SET completed = 1 WHERE id = ?", (task_id,))
                    connection.execute(
                        """INSERT INTO journal (task_id, operation, source, destination, quantity)
                           VALUES (?, ?, ?, ?, ?)""",
                        (task_id, requested[1], source, destination, quantity),
                    )
                    task = (requested[0], requested[1], 1)

        balances = dict(connection.execute("SELECT address, quantity FROM inventory WHERE product_id='P0001'"))
        details = task_details(connection, task) if task else None
        product, source, destination, quantity, title = details or (None, None, None, None, "")
        valid_codes = [PRODUCTS[product]["barcode"]] if product else []
        if product == "P0001":
            valid_codes.append(PRODUCT_CODE)
        state = "absent" if task is None else ("completed" if task[2] else "pending")
        return {
            "id": task[0] if task else None,
            "state": state,
            "requires_scan": bool(task and task[1] in PICK_OPERATIONS),
            "title": title,
            "source": source, "destination": destination, "quantity": quantity,
            "product": PRODUCTS[product]["product_name"] if product else None,
            "valid_codes": valid_codes,
            "product_id": product,
            "label_address": (source if task and task[1] == "move" and not connection.execute(
                "SELECT 1 FROM move_label_stage WHERE task_id=?", (task[0],)
            ).fetchone() else (destination or source)),

            "stock": balances.get("A-1-1", 0), "other_stock": balances.get("A-1-2", 0),
            "error": error,
        }


def mobile_move(database, payload):
    product, source, destination, quantity, title = validate_task("move", payload)
    request_id = str(UUID(str(payload.get("request_id"))))
    if payload.get("code") != PRODUCTS[product]["barcode"] and not (
        product == "P0001" and payload.get("code") == PRODUCT_CODE
    ):
        raise ValueError("Код товара не совпадает.")
    with closing(sqlite3.connect(database)) as connection, connection:
        connection.execute("BEGIN IMMEDIATE")
        previous = connection.execute(
            "SELECT task_id FROM mobile_moves WHERE request_id=?", (request_id,)
        ).fetchone()
        if previous:
            details = task_details(connection, (previous[0], "move", 1))
            if details[:4] != (product, source, destination, quantity):
                raise ValueError("Номер операции уже использован.")
            return {"id": previous[0], "error": None}
        debit = connection.execute(
            "UPDATE inventory SET quantity=quantity-? WHERE address=? AND product_id=? AND quantity>=?",
            (quantity, source, product, quantity),
        )
        if not debit.rowcount:
            raise ValueError("Недостаточно товара в исходной ячейке.")
        credit(connection, destination, product, quantity)
        task_id = connection.execute("INSERT INTO tasks(operation,completed) VALUES ('move',1)").lastrowid
        connection.execute("INSERT INTO task_details VALUES (?,?,?,?,?,?)",
                           (task_id, product, source, destination, quantity, title))
        connection.execute("INSERT INTO journal(task_id,operation,source,destination,quantity) VALUES (?,'move',?,?,?)",
                           (task_id, source, destination, quantity))
        connection.execute("INSERT INTO mobile_moves VALUES (?,?)", (request_id, task_id))
        return {"id": task_id, "error": None}


class WarehouseHandler(BaseHTTPRequestHandler):
    def send_content(self, body, content_type, status=HTTPStatus.OK):
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def send_json(self, payload, status=HTTPStatus.OK):
        self.send_content(json.dumps(payload).encode(), "application/json", status)

    def authorized(self):
        if not PASSWORD:
            return True
        token = base64.b64encode(f"warehouse:{PASSWORD}".encode()).decode()
        provided = self.headers.get("Authorization", "").encode()
        if hmac.compare_digest(provided, f"Basic {token}".encode()):
            return True
        self.send_response(HTTPStatus.UNAUTHORIZED)
        self.send_header("WWW-Authenticate", 'Basic realm="Warehouse", charset="UTF-8"')
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Type", "text/plain; charset=utf-8")
        self.send_header("Content-Length", "0")
        self.end_headers()
        return False

    def do_GET(self):
        if self.path != "/health" and not self.authorized():
            return
        if self.path == "/":
            self.send_content(Path(__file__).with_name("operator.html").read_bytes(), "text/html; charset=utf-8")
        elif self.path in {"/qr-correct.png", "/qr-wrong.png"}:
            label = Path(__file__).with_name(self.path[1:])
            self.send_content(label.read_bytes(), "image/png")
        elif self.path == "/health":
            self.send_json({"service": "warehouse-test", "status": "ok"})
        elif urlsplit(self.path).path == "/balance":
            address = parse_qs(urlsplit(self.path).query).get("address", [""])[0]
            balance = warehouse_snapshot(DATABASE, address)
            if balance is None:
                self.send_json({"address": address, "items": [], "error": "Ячейка не найдена."},
                               HTTPStatus.NOT_FOUND)
            else:
                self.send_json(balance)
        elif self.path == "/warehouse":
            self.send_json(warehouse_snapshot(DATABASE))
        elif self.path == "/task":
            self.send_json(task_status(DATABASE))
        else:
            self.send_error(HTTPStatus.NOT_FOUND)

    def do_POST(self):
        if not self.authorized():
            return
        parts = self.path.split("/")
        if self.path in {"/task/create", "/move"}:
            try:
                length = int(self.headers.get("Content-Length", "0"))
                if not 0 < length <= 4096:
                    raise ValueError()
                payload = json.loads(self.rfile.read(length))
                operation = payload.get("operation") if isinstance(payload, dict) else None
                if self.path != "/move" and not isinstance(operation, str):
                    raise ValueError()
            except (ValueError, UnicodeError):
                self.send_json({"error": "Проверь данные задания."}, HTTPStatus.BAD_REQUEST)
                return
            if self.path == "/move":
                try:
                    result = mobile_move(DATABASE, payload)
                except ValueError as exc:
                    result = {"error": str(exc)}
            else:
                result = task_status(DATABASE, "create", operation=operation, payload=payload)
        elif parts[:3] == ["", "task", "create"] and len(parts) == 4 and parts[3] in OPERATIONS:
            result = task_status(DATABASE, "create", operation=parts[3])
        elif parts[:3] == ["", "task", "labels"] and len(parts) == 4 and parts[3].isascii() and parts[3].isdigit() and len(parts[3]) <= 18:
            result = task_status(DATABASE, "labels", task_id=int(parts[3]))
        elif parts[:3] == ["", "task", "confirm"] and len(parts) == 4 and parts[3].isascii() and parts[3].isdigit() and len(parts[3]) <= 18:
            result = task_status(DATABASE, "confirm", task_id=int(parts[3]),
                                 code=self.headers.get("X-Product-Code"),
                                 cell_code=self.headers.get("X-Location-Code"))
        else:
            self.send_error(HTTPStatus.NOT_FOUND)
            return
        self.send_json(result, HTTPStatus.CONFLICT if result["error"] else HTTPStatus.OK)



if __name__ == "__main__":
    if os.environ.get("WAREHOUSE_HOSTED") == "1" and (len(PASSWORD) < 20 or not DATABASE.is_absolute()):
        raise SystemExit("Hosted mode requires WAREHOUSE_PASSWORD (20+ characters) and an absolute database path.")
    DATABASE.parent.mkdir(parents=True, exist_ok=True)
    initialize(DATABASE)
    port = int(os.environ.get("PORT", "8765"))
    with ThreadingHTTPServer(("0.0.0.0", port), WarehouseHandler) as server:
        print(f"Оператор: http://localhost:{port}", flush=True)
        server.serve_forever()
