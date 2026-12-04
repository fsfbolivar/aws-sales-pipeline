import sys
from awsglue.utils import getResolvedOptions
from pyspark.sql import SparkSession
from pyspark.sql import functions as F
from pyspark.sql.types import (
    StructType, StructField, LongType, StringType,
    IntegerType, DecimalType, DateType,
)

args = getResolvedOptions(sys.argv, ["bucket", "ingestion_date"])
bucket = args["bucket"]
ingestion_date = args["ingestion_date"]

spark = SparkSession.builder.appName("sales-csv-to-parquet").getOrCreate()

schema = StructType([
    StructField("order_id", LongType(), True),
    StructField("customer_id", StringType(), True),
    StructField("product", StringType(), True), 
    StructField("quantity", IntegerType(), True),
    StructField("unit_price", DecimalType(12, 2), True),
    StructField("order_date", DateType(), True),
    StructField("status", StringType(), True)
])

source_path = f"s3://{bucket}/landing/sales/ingestion_date={ingestion_date}/"
target_path = f"s3://{bucket}/raw/sales_raw/"

df = (
    spark.read
    .option("header", "true")
    .option("dateFormat", "yyyy-MM-dd")
    .schema(schema)
    .csv(source_path)
)

filas = df.count()
if filas == 0:
    raise ValueError(f"No se encontraron filas en {source_path}")

df_raw = (
    df.withColumn("load_timestamp", F.current_timestamp())
      .withColumn("ingestion_date", F.lit(ingestion_date))
)

(
    df_raw.write
    .mode("overwrite")
    .partitionBy("ingestion_date")
    .parquet(target_path)
)
