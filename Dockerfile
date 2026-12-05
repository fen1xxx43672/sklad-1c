FROM python:3.13-slim
WORKDIR /app
COPY health_server.py operator.html qr-correct.png qr-wrong.png ./
COPY data/ ./data/
ENV PYTHONUNBUFFERED=1 WAREHOUSE_HOSTED=1 WAREHOUSE_DB_PATH=/warehouse-data/warehouse.sqlite3
CMD ["python", "health_server.py"]
