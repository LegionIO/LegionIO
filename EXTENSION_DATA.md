# Extension schema and model ownership

Extension data bootstrap requires Data 1.11.26 or later. `Core#build_data` still
selects the extension's existing data directory. The Host skips migration when
that directory contains no migration files.

Pending migrations run through `Legion::Data::Migration.migrate_extension`, using
the original `extensions.schema_version` journal, extension namespace and name.
Data owns journal access and updates; the Host does not write the version again.
Existing row identities and operator flags are retained.

The Host requires model files, then uses public `models_class` as before.
Its inherited default selects the extension Data::Model namespace.
Data owns only dataset binding and association-cache cleanup through
`Legion::Data::Models.bind_model(model:)`, selecting the current store internally.
No new file loader, namespace selector or second binder is introduced.

The existing `legion/extensions/data/migrator` require and
`Legion::Extensions::Data::Migrator` constant remain supported. The constant is
the same class object as `Legion::Data::Migration::Extension`, not a second
subclass. Its constructor, `run` and `is_current?` retain the native SDK contract.
`Data#migrate_class` obtains a current native migrator instead of caching a
database-bound instance. The Host's `Data#run` still returns `true` when current
and the extension record after an applied migration.

No database handle is passed into application migration or model-loading calls.
This handoff adds no schema, migration rewrite, transaction, lock, actor,
permission, workflow activation or service action.
