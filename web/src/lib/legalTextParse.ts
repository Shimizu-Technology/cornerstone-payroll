// Parses the employee app's legal wording (the Markdown subset described in
// legalText.tsx) into sections of paragraphs and bullet lists.

export type LegalBlock =
  | { type: 'paragraph'; text: string }
  | { type: 'list'; items: string[] };

export interface LegalSection {
  heading?: { text: string; level: 1 | 2 };
  blocks: LegalBlock[];
}

const HEADING = /^(#{1,3})\s+(.+)$/;
const BULLET = /^[-*]\s+(.+)$/;

function isMarkdown(text: string): boolean {
  // Spaces and tabs only: `\s*` would also cross newlines, which turns a
  // run of blank lines into quadratic backtracking.
  return /^[ \t]*(#{1,3}[ \t]|[-*][ \t])/m.test(text);
}

function splitBlocks(text: string): string[][] {
  return text.replace(/\r\n?/g, '\n').split(/\n\s*\n/)
    .map((block) => block.split('\n').map((line) => line.trim()).filter(Boolean))
    .filter((lines) => lines.length > 0);
}

export function parseLegalText(text: string): LegalSection[] {
  const sections: LegalSection[] = [];
  if (!isMarkdown(text)) {
    for (const lines of splitBlocks(text)) {
      sections.push(lines.length >= 2
        ? { heading: { text: lines[0], level: 1 }, blocks: [{ type: 'paragraph', text: lines.slice(1).join(' ') }] }
        : { blocks: [{ type: 'paragraph', text: lines[0] }] });
    }
    return sections;
  }

  let current: LegalSection = { blocks: [] };
  const flush = (): void => {
    if (current.heading || current.blocks.length) sections.push(current);
  };
  for (const lines of splitBlocks(text)) {
    let paragraph: string[] = [];
    let list: string[] = [];
    const endParagraph = (): void => {
      if (paragraph.length) current.blocks.push({ type: 'paragraph', text: paragraph.join(' ') });
      paragraph = [];
    };
    const endList = (): void => {
      if (list.length) current.blocks.push({ type: 'list', items: list });
      list = [];
    };
    for (const line of lines) {
      const heading = HEADING.exec(line);
      const bullet = BULLET.exec(line);
      if (heading) {
        endParagraph();
        endList();
        flush();
        current = { heading: { text: heading[2].trim(), level: heading[1].length === 3 ? 2 : 1 }, blocks: [] };
      } else if (bullet) {
        endParagraph();
        list.push(bullet[1].trim());
      } else {
        endList();
        paragraph.push(line);
      }
    }
    endParagraph();
    endList();
  }
  flush();
  return sections;
}
