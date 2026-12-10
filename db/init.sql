-- Runs once, the first time the Postgres container starts with an empty volume.
-- One database per service. The services create their own tables.
CREATE DATABASE users_db;
CREATE DATABASE products_db;
CREATE DATABASE orders_db;
