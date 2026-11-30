// Writes sheetjs_export.xlsx the way SheetJS (xlsx 0.18.5) exports a workbook:
// stored parts and a [Content_Types].xml that declares a macro-enabled type
// for "bin" with no .bin part. Regenerate with:
//   npm install --ignore-scripts xlsx@0.18.5 && node sheetjs_export.js sheetjs_export.xlsx
const XLSX = require("xlsx");
const wb = XLSX.utils.book_new();
const boh = XLSX.utils.aoa_to_sheet([
  ["MOSA'S TIPS - BOH"],
  ["", "Pay period end", new Date(Date.UTC(2026, 10, 15))],
  ["", "Pay date", new Date(Date.UTC(2026, 10, 20))],
  ["#", "Employee", "Last Name", "First Name", "Position", "Tip Amount"],
  [1, "Avery Sample", "Sample", "Avery", "Cook", 125.5],
  [2, "Blake Example", "Example", "Blake", "Dish", 80],
], { cellDates: true });
XLSX.utils.book_append_sheet(wb, boh, "TIPS - BOH");
const notes = XLSX.utils.aoa_to_sheet([["Note", "Value"], ["Total", { f: "SUM(1,2)", t: "n", v: 3 }]]);
XLSX.utils.book_append_sheet(wb, notes, "Notes");
XLSX.writeFile(wb, process.argv[2], { bookType: "xlsx" });
