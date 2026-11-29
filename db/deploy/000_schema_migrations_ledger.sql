CREATE TABLE IF NOT EXISTS public.schema_migrations (
  filename   text PRIMARY KEY
               CHECK (filename ~ '^[0-9]{3}_[a-z0-9_]+\.sql$'),
  sha256     text NOT NULL
               CHECK (sha256 ~ '^[0-9a-f]{64}$'),
  baseline   boolean NOT NULL DEFAULT false,
  applied_at timestamptz NOT NULL DEFAULT now()
);
