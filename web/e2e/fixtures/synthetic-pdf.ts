export function twoPagePdf(): Buffer {
  const shapes = ['1 0 0 rg 20 20 160 160 re f', '0 0 1 rg 20 20 160 160 re f'];
  const objects = [
    '<< /Type /Catalog /Pages 2 0 R >>',
    '<< /Type /Pages /Kids [3 0 R 5 0 R] /Count 2 >>',
    '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 200] /Resources << >> /Contents 4 0 R >>',
    `<< /Length ${shapes[0].length} >>\nstream\n${shapes[0]}\nendstream`,
    '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 200] /Resources << >> /Contents 6 0 R >>',
    `<< /Length ${shapes[1].length} >>\nstream\n${shapes[1]}\nendstream`,
  ];
  let contents = '%PDF-1.4\n';
  const offsets = [0];
  objects.forEach((object, index) => {
    offsets.push(Buffer.byteLength(contents));
    contents += `${index + 1} 0 obj\n${object}\nendobj\n`;
  });
  const xref = Buffer.byteLength(contents);
  contents += `xref\n0 ${objects.length + 1}\n0000000000 65535 f \n`;
  offsets.slice(1).forEach((offset) => { contents += `${String(offset).padStart(10, '0')} 00000 n \n`; });
  contents += `trailer\n<< /Size ${objects.length + 1} /Root 1 0 R >>\nstartxref\n${xref}\n%%EOF\n`;
  return Buffer.from(contents);
}

/**
 * A letter-size PDF laid out like a posted tax form: two copies on page 1, with made-up amounts in
 * the right half, and a page of instructions.
 */
export function taxFormPdf(title: string): Buffer {
  const line = (x: number, y: number, size: number, text: string) => `BT /F1 ${size} Tf ${x} ${y} Td (${text}) Tj ET`;
  const copy = (name: string, lift: number) => [
    line(40, lift + 360, 11, `${name} ${title}`), line(40, lift + 320, 9, 'Example Worker'),
    line(335, lift + 333, 6.5, '1 Wages, tips, other compensation'), line(335, lift + 317, 9, '30000.00'),
    line(458, lift + 333, 6.5, '2 Income tax withheld'), line(458, lift + 317, 9, '2000.00'),
    `36 ${lift + 312} 294 32 re S 331 ${lift + 312} 121 32 re S 454 ${lift + 312} 120 32 re S`,
  ].join('\n');
  const pages = [`${copy('Copy B', 396)}\n${copy('Copy C', 0)}`, line(40, 740, 11, 'Instructions')];
  const objects = [
    '<< /Type /Catalog /Pages 2 0 R >>',
    '<< /Type /Pages /Kids [4 0 R 6 0 R] /Count 2 >>',
    '<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>',
    ...pages.flatMap((stream, index) => [
      `<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 3 0 R >> >> /Contents ${5 + index * 2} 0 R >>`,
      `<< /Length ${stream.length} >>\nstream\n${stream}\nendstream`,
    ]),
  ];
  let body = '%PDF-1.4\n';
  const offsets = objects.map((object, index) => {
    const offset = body.length;
    body += `${index + 1} 0 obj\n${object}\nendobj\n`;
    return offset;
  });
  const xref = body.length;
  body += `xref\n0 ${objects.length + 1}\n0000000000 65535 f \n${offsets.map((offset) => `${String(offset).padStart(10, '0')} 00000 n \n`).join('')}`;
  return Buffer.from(`${body}trailer\n<< /Size ${objects.length + 1} /Root 1 0 R >>\nstartxref\n${xref}\n%%EOF\n`);
}
