#!/bin/bash
set -e

# Ensure PostgreSQL data directory has strict 0700 permissions required by Postgres
mkdir -p /var/lib/postgresql/data/patroni
chmod 700 /var/lib/postgresql/data/patroni

exec patroni "$@"
