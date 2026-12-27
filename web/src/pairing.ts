/**
 * The code in an address like https://mac.example.ts.net:8444/#7K3M-Q9TD, or
 * "". It is removed from the address, so it doesn't stay in the history.
 */
export function takeCode(): string {
  const code = window.location.hash.slice(1);
  if (!/^[0-9a-z]{4}-?[0-9a-z]{4}$/i.test(code)) return "";
  window.history.replaceState(null, "", window.location.pathname + window.location.search);
  return code;
}
