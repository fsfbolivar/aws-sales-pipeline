import re
from datetime import datetime
from urllib.parse import unquote_plus

import boto3

s3 = boto3.client("s3")

EXPECTED_COLUMNS = ["order_id", "customer_id", "product", "quantity",
                    "unit_price", "order_date", "status"]
KEY_PATTERN = re.compile(r"^landing/sales/ingestion_date=(\d{4}-\d{2}-\d{2})/[^/]+\.csv$")
MAX_BYTES = 100 * 1024 * 1024  # 100 MB


class ValidationError(Exception):
    """El archivo no cumple el contrato de entrada."""


def lambda_handler(event, context):
    bucket = event["bucket"]
    key = unquote_plus(event["key"])

    # 1. La ruta debe cumplir el patron y la fecha debe ser valida
    match = KEY_PATTERN.match(key)
    if not match:
        raise ValidationError(f"Ruta inesperada: {key}")
    ingestion_date = match.group(1)
    try:
        datetime.strptime(ingestion_date, "%Y-%m-%d")
    except ValueError:
        raise ValidationError(f"Fecha invalida en la ruta: {ingestion_date}")

    # 2. El archivo no puede estar vacio ni ser enorme
    size = s3.head_object(Bucket=bucket, Key=key)["ContentLength"]
    if size == 0:
        raise ValidationError(f"Archivo vacio: {key}")
    if size > MAX_BYTES:
        raise ValidationError(f"Archivo demasiado grande ({size} bytes): {key}")

    # 3. El encabezado debe ser exactamente el esperado (sin descargar todo el archivo)
    head = s3.get_object(Bucket=bucket, Key=key, Range="bytes=0-8191")["Body"].read()
    lines = head.decode("utf-8-sig").splitlines()
    first_line = lines[0] if lines else ""
    header = [c.strip() for c in first_line.split(",")]
    if header != EXPECTED_COLUMNS:
        raise ValidationError(f"Encabezado invalido: {header}")

    # 4. Debe haber al menos una fila de datos
    if len(lines) < 2 or not lines[1].strip():
        raise ValidationError(f"Sin filas de datos: {key}")

    return {"bucket": bucket, "key": key, "ingestion_date": ingestion_date}
