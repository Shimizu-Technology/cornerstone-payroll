// Renders the employee app's legal wording (Terms, Privacy Notice and the
// e-delivery consents) from the small Markdown subset admins write in
// Settings → Employee app legal text (api EmployeeLegalText):
//
//   ## Heading          a section heading (### for a smaller one)
//   - item              a bullet point
//   **bold**            bold words inside a line
//   a blank line        starts a new paragraph
//
// Everything is rendered as React text, never as HTML, so the wording can't
// carry markup or scripts. Wording without any "#" or "- " line uses the
// earlier disclosure rule: in a block of two or more lines, the first line is
// the heading.
import { Fragment, type ReactElement, type ReactNode } from 'react';
import { parseLegalText } from './legalTextParse';

/** `**bold**` inside a line; everything else is plain text. */
function inline(text: string): ReactNode {
  const parts = text.split(/\*\*(.+?)\*\*/g);
  if (parts.length === 1) return text;
  return parts.map((part, index) => (index % 2 === 1 ? <strong key={index}>{part}</strong> : <Fragment key={index}>{part}</Fragment>));
}

export interface LegalTextClasses {
  root?: string;
  section?: string;
  heading?: string;
  subheading?: string;
  paragraph?: string;
  list?: string;
}

export function LegalText({ text, classes = {}, headingLevel = 3 }: { text: string; classes?: LegalTextClasses; headingLevel?: 2 | 3 }): ReactElement {
  const Heading = headingLevel === 2 ? 'h2' : 'h3';
  const Subheading = headingLevel === 2 ? 'h3' : 'h4';
  return (
    <div className={classes.root}>
      {parseLegalText(text).map((section, index) => (
        <div key={index} className={classes.section}>
          {section.heading && (section.heading.level === 1
            ? <Heading className={classes.heading}>{inline(section.heading.text)}</Heading>
            : <Subheading className={classes.subheading ?? classes.heading}>{inline(section.heading.text)}</Subheading>)}
          {section.blocks.map((block, blockIndex) => (block.type === 'list'
            ? <ul key={blockIndex} className={classes.list}>{block.items.map((item, itemIndex) => <li key={itemIndex}>{inline(item)}</li>)}</ul>
            : <p key={blockIndex} className={classes.paragraph}>{inline(block.text)}</p>))}
        </div>
      ))}
    </div>
  );
}
