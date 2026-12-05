FROM python:3.12-slim

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1

# Versiones fijadas: las mismas que probaste en local
RUN pip install --no-cache-dir dbt-core==1.12.8 dbt-athena==1.11.3

# Usuario sin privilegios; el directorio de trabajo es suyo para que dbt pueda escribir target/ y logs/
RUN useradd --create-home --uid 1000 dbtuser \
 && mkdir /dbt \
 && chown dbtuser:dbtuser /dbt

WORKDIR /dbt
USER dbtuser
COPY --chown=dbtuser:dbtuser . /dbt

# El subcomando se puede sobrescribir al lanzar la tarea (dbt test, dbt run, ...)
ENTRYPOINT ["dbt"]
CMD ["build", "--profiles-dir", "."]
