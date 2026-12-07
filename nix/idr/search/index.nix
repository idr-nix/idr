{
  lib,
  nix,
  nushell,
  runCommand,
  sqlite,
}: let
  mkIndex = {
    kind,
    source,
    release ? false,
    system ? null,
    # Overrides the inventory's batch size, chosen from available memory when empty.
    batchSize ? "",
  }:
    runCommand "idr-search-${kind}.sqlite" ({
        nativeBuildInputs = [sqlite] ++ lib.optionals release [(lib.getBin nix) nushell];
      }
      // lib.optionalAttrs (batchSize != "") {IDR_SEARCH_BATCH_SIZE = batchSize;}) ''
      mkdir catalog
      ${
        if release
        then ''
          NIX_STATE_DIR="$TMPDIR" NIX_PATH= nu -n --no-std-lib --no-history ${../../scripts/idr-search-inventory.nu} \
            ${./inventory.nix} ${source} ${lib.escapeShellArg system} catalog
        ''
        else ''ln -s ${source} catalog/source.json''
      }

      sqlite3 -batch -bail "$out" <<'SQL'
      PRAGMA journal_mode = OFF;
      BEGIN;
      CREATE TABLE entries (
        name TEXT NOT NULL UNIQUE,
        description TEXT NOT NULL,
        keywords TEXT NOT NULL,
        details JSON NOT NULL
      );
      ${inserts.${kind}}
      CREATE VIRTUAL TABLE search USING fts5(
        name, description, keywords, content='entries', content_rowid='rowid', prefix='2 3'
      );
      INSERT INTO search(search) VALUES ('rebuild');
      COMMIT;
      SQL
    '';

  inserts = {
    options = ''
      INSERT INTO entries
      SELECT key, coalesce(value->>'description', '''), ''', json_remove(value, '$.description')
      FROM fsdir('catalog') AS file, json_each(readfile(file.name))
      WHERE file.name GLOB '*.json';
    '';
    packages = ''
      INSERT INTO entries
      SELECT key,
        coalesce(value->>'$.meta.description', '''),
        coalesce(value->>'pname', ''') || ' ' ||
        coalesce(value->>'$.meta.mainProgram', ''') || ' ' ||
        coalesce(value->>'$.meta.longDescription', '''),
        json_object(
          'version', value->>'version',
          'pname', value->>'pname',
          'mainProgram', value->>'$.meta.mainProgram',
          'homepage', value->'$.meta.homepage',
          'license', value->'$.meta.license',
          'platforms', value->'$.meta.platforms',
          'position', value->>'$.meta.position',
          'outputs', value->'outputs',
          'broken', value->'$.meta.broken'
        )
      FROM fsdir('catalog') AS file, json_each(readfile(file.name), '$.packages')
      WHERE file.name GLOB '*.json' AND coalesce(value->>'$.meta.unsupported', 0) = 0;
    '';
  };
in
  mkIndex
