// Used by the end-to-end tests: a branch that only one input reaches.
export function classify(n) {
  if (n === 4242) {
    return 'magic';
  }
  return n > 0 ? 'positive' : 'not positive';
}
