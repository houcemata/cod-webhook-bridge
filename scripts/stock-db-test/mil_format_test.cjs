// Checks the shared money formatter (mil) in public/stock.html. Usage: node mil_format_test.cjs
const fs = require('fs'), path = require('path');
const src = fs.readFileSync(path.join(__dirname, '../../public/stock.html'), 'utf8');
const grab = name => { const i = src.indexOf(name); if (i < 0) throw new Error('missing ' + name); return src.slice(i, src.indexOf('\n', i)); };
const mil = new Function([grab('const nf='), grab('const n='), grab('const fmt='), grab('const mil='), 'return mil'].join('\n'))();
const cases = [[6764719, '676.47m'], [7600, '0.76m'], [1000, '0.1m'], [10000, '1m'], [-36847.88, '−3.68m'], [0, '0m'],
  [6180, '0.62m'], [150, '0.02m'], [40, '0m'], [-40, '0m'], [-1000, '−0.1m'], ['29688.00', '2.97m'], [null, '0m'], [12500000, '1,250m']];
let bad = 0;
for (const [v, want] of cases) { const got = mil(v); if (got !== want) bad++; console.log((got === want ? 'ok  ' : 'FAIL') + ' mil(' + v + ') = ' + got + (got === want ? '' : ', want ' + want)); }
console.log(bad ? 'FAILED ' + bad : 'passed ' + cases.length + '/' + cases.length);
process.exit(bad ? 1 : 0);
