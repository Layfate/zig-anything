'use strict';
// Used by the end-to-end tests: a CommonJS module.

function double(n) {
  return n * 2;
}

function quadruple(n) {
  return double(double(n));
}

module.exports = { double, quadruple };
