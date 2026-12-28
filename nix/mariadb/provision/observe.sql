-- Prints one JSON object per line.
SET SESSION sql_mode = 'STRICT_ALL_TABLES', max_statement_time = 30;

SELECT JSON_OBJECT('kind', 'synced')
FROM information_schema.GLOBAL_STATUS
WHERE (VARIABLE_NAME = 'WSREP_LOCAL_STATE' AND VARIABLE_VALUE = '4')
   OR (VARIABLE_NAME = 'WSREP_READY' AND VARIABLE_VALUE = 'ON')
   OR (VARIABLE_NAME = 'WSREP_CLUSTER_STATUS' AND VARIABLE_VALUE = 'Primary')
HAVING COUNT(*) = 3;

SELECT JSON_OBJECT('kind', 'database', 'name', SCHEMA_NAME)
FROM information_schema.SCHEMATA;

-- Roles have an empty host. Accounts are read before the ledger, which records
-- each one before it is created: a managed account never looks unmanaged.
SELECT JSON_OBJECT(
  'kind', 'account',
  'login', User,
  'host', Host,
  'plugin', JSON_VALUE(Priv, '$.plugin'),
  'hash', JSON_VALUE(Priv, '$.authentication_string'),
  'locked', IF(IFNULL(JSON_VALUE(Priv, '$.account_locked'), '0') IN ('1', 'true'), 'yes', 'no'))
FROM mysql.global_priv
WHERE Host <> '';

SELECT JSON_OBJECT(
  'kind', 'grant',
  'grantee', GRANTEE,
  'pattern', TABLE_SCHEMA,
  'privilege', PRIVILEGE_TYPE,
  'grantable', IS_GRANTABLE)
FROM information_schema.SCHEMA_PRIVILEGES;

SET @ledger = (
  SELECT COUNT(*) FROM information_schema.TABLES
  WHERE TABLE_SCHEMA = 'idr_provision' AND TABLE_NAME = 'accounts_v1');
EXECUTE IMMEDIATE IF(@ledger, 'SELECT JSON_OBJECT(''kind'', ''ledger'')', 'DO 0');
EXECUTE IMMEDIATE IF(@ledger,
  'SELECT JSON_OBJECT(''kind'', ''owned'', ''login'', login, ''host'', host, ''grants'', JSON_COMPACT(granted)) FROM idr_provision.accounts_v1',
  'DO 0');

SELECT JSON_OBJECT('kind', 'session', 'login', USER)
FROM information_schema.PROCESSLIST
GROUP BY BINARY USER;
