CREATE EXTERNAL TABLE IF NOT EXISTS sales_raw.sales_raw (
  order_id       bigint,
  customer_id    string,
  product        string,
  quantity       int,
  unit_price     decimal(12,2),
  order_date     date,
  status         string,
  load_timestamp timestamp
)
PARTITIONED BY (ingestion_date string)
STORED AS PARQUET
LOCATION 's3://__BUCKET__/raw/sales_raw/'
TBLPROPERTIES (
  'projection.enabled' = 'true',
  'projection.ingestion_date.type' = 'date',
  'projection.ingestion_date.format' = 'yyyy-MM-dd',
  'projection.ingestion_date.range' = '2026-01-01,NOW',
  'projection.ingestion_date.interval' = '1',
  'projection.ingestion_date.interval.unit' = 'DAYS',
  'storage.location.template' = 's3://__BUCKET__/raw/sales_raw/ingestion_date=${ingestion_date}'
);
