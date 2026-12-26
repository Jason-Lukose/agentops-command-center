// During an upgrade the old version runs against the new schema, and after a
// rollback it stays there (K-16). These rules catch the usual ways to break it.
// They read the text of the SQL, so they are a safety net for review, not proof.

/** Allows one statement, with a reason: `-- previous-version-safe: nothing has read this since 0.2` */
const ALLOW = /--\s*previous-version-safe:\s*\S+/;

const RULES: [pattern: RegExp, problem: string][] = [
  [/\bDROP\s+(TABLE|COLUMN|TYPE|VIEW|SCHEMA)\b/i, "removes something the old version may use"],
  [/\bRENAME\b/i, "renames something the old version may use"],
  [/\bALTER\s+COLUMN\s+\S+\s+(SET\s+DATA\s+)?TYPE\b/i, "changes a column's type"],
  [/\bSET\s+NOT\s+NULL\b/i, "the old version may still write NULL"],
  [/\bDROP\s+DEFAULT\b/i, "the old version may rely on the default"],
  [/\bALTER\s+TYPE\b[\s\S]*\bADD\s+VALUE\b/i, "the old version cannot read a new enum value"],
  [/^\s*(TRUNCATE|DELETE)\b/i, "deletes data"],
];

/** These are safe on a table created in the same migration, because no old version uses it. */
const EXISTING_TABLE_RULES: [pattern: RegExp, problem: string][] = [
  [/\bADD\s+(CONSTRAINT|UNIQUE|CHECK|FOREIGN|PRIMARY)\b/i, "the old version may write rows this refuses"],
  [/\bCREATE\s+UNIQUE\s+INDEX\b/i, "the old version may write rows this refuses"],
  [/\bCREATE\s+INDEX\s+(?!CONCURRENTLY\b)/i, "blocks writes while it builds. Use CONCURRENTLY"],
];

const withoutComments = (sql: string) => sql.replace(/--.*$/gm, "").replace(/\/\*[\s\S]*?\*\//g, "");

/** One line per problem. Empty means that the previous version should keep working. */
export function migrationProblems(sql: string): string[] {
  const table = `(?:"?public"?\\.)?"?(\\w+)"?`;
  const created = new Set(
    [...withoutComments(sql).matchAll(new RegExp(`CREATE TABLE (?:IF NOT EXISTS )?${table}`, "gi"))].map(
      (match) => match[1],
    ),
  );

  return sql.split(";").flatMap((raw) => {
    if (ALLOW.test(raw)) return [];
    const statement = withoutComments(raw).trim();
    const target = statement.match(new RegExp(`(?:ALTER TABLE(?: ONLY)?|\\bON) ${table}`, "i"))?.[1];
    const rules = target && created.has(target) ? RULES : [...RULES, ...EXISTING_TABLE_RULES];
    const problems = rules.filter(([pattern]) => pattern.test(statement)).map(([, problem]) => problem);

    // One ALTER TABLE can add several columns, so look at each part.
    for (const part of statement.split(/,(?=\s*ADD\b)/i)) {
      if (/\bADD\s+COLUMN\b/i.test(part) && /\bNOT\s+NULL\b/i.test(part) && !/\bDEFAULT\b/i.test(part)) {
        problems.push("the old version does not fill this required column. Give it a default");
      }
    }
    return problems.map((problem) => `${statement.replace(/\s+/g, " ").slice(0, 80)}: ${problem}`);
  });
}
