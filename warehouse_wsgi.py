"""WSGI entry point for the warehouse on a shared Python host."""
from http import HTTPStatus
from pathlib import Path
from urllib.parse import quote

import health_server

SECRET = Path.home() / ".warehouse-password"
health_server.DATABASE = Path.home() / "warehouse-data" / "warehouse.sqlite3"


class WSGIRequest(health_server.WarehouseHandler):
    def __init__(self, environ):
        self.path = quote(environ["PATH_INFO"], safe="/")
        query = environ.get("QUERY_STRING")
        if query:
            self.path += "?" + query
        self.rfile = environ["wsgi.input"]
        self.headers = {
            "Content-Length": environ.get("CONTENT_LENGTH", ""),
            "Authorization": environ.get("HTTP_AUTHORIZATION", ""),
            "X-Product-Code": environ.get("HTTP_X_PRODUCT_CODE", ""),
            "X-Location-Code": environ.get("HTTP_X_LOCATION_CODE", ""),
        }
        self.response_headers = []
        self.body = b""

    def send_response(self, status, message=None):
        self.status = f"{status} {HTTPStatus(status).phrase}"

    def send_header(self, key, value):
        self.response_headers.append((key, value))

    def end_headers(self):
        pass

    def send_content(self, body, content_type, status=HTTPStatus.OK):
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.body = body

    def send_error(self, code, message=None, explain=None):
        self.send_json({"error": message or HTTPStatus(code).phrase}, code)


def build_application():
    password = SECRET.read_text(encoding="utf-8").strip() if SECRET.is_file() else ""
    if len(password) < 20:
        def unconfigured(environ, start_response):
            body = b"Warehouse password has not been configured."
            start_response("503 Service Unavailable", [
                ("Content-Type", "text/plain"), ("Content-Length", str(len(body)))
            ])
            return [body]
        return unconfigured

    health_server.PASSWORD = password
    health_server.DATABASE.parent.mkdir(parents=True, exist_ok=True)
    health_server.initialize(health_server.DATABASE)

    def serve(environ, start_response):
        request = WSGIRequest(environ)
        method = environ["REQUEST_METHOD"]
        if method == "GET":
            request.do_GET()
        elif method == "POST":
            request.do_POST()
        else:
            request.send_error(HTTPStatus.METHOD_NOT_ALLOWED)
        start_response(request.status, request.response_headers)
        return [request.body]

    return serve


application = build_application()
