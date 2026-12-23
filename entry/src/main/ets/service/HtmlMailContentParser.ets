import { MailContentBlock, MailContentBlockType } from '../model/MailModels';

export class HtmlMailContentParser {
  private readonly maximumBlocks: number = 1000;
  private blocks: MailContentBlock[] = [];
  private text: string = '';
  private currentType: MailContentBlockType = MailContentBlockType.PARAGRAPH;
  private currentLevel: number = 0;
  private quoteDepth: number = 0;
  private gmailQuoteDepth: number = 0;
  private listOrdered: boolean[] = [];
  private listCounters: number[] = [];
  private currentOrdered: boolean = false;
  private currentPosition: number = 0;
  private inCode: boolean = false;
  private inTable: boolean = false;
  private tableDepth: number = 0;
  private cellText: string = '';
  private row: string[] = [];
  private rows: string[][] = [];
  private tableFlowText: string = '';
  private tableFlowBlocks: MailContentBlock[] = [];
  private tableHasHeader: boolean = false;
  private tableHasBorders: boolean = false;
  private tableIsPresentation: boolean = false;
  private anchorUrl: string = '';
  private anchorText: string = '';

  parse(html: string): MailContentBlock[] {
    this.reset();
    const cleaned: string = html
      .replace(/<!--?[\s\S]*?-->/g, '')
      .replace(/<head\b[\s\S]*?<\/head>/gi, '')
      .replace(/<(?:script|style|iframe|object|embed)\b[\s\S]*?<\/(?:script|style|iframe|object|embed)>/gi, '')
      .replace(/<\/?(?:head|script|style|iframe|object|embed|form)\b[^>]*>/gi, '')
      .substring(0, 2000000);
    const tokens: string[] = cleaned.match(/<[^>]*>|[^<]+/g) ?? [];
    for (let index: number = 0; index < tokens.length && this.blocks.length < this.maximumBlocks; index++) {
      const token: string = tokens[index];
      if (token.startsWith('<')) {
        this.consumeTag(token);
      } else {
        this.consumeText(token);
      }
    }
    this.finishTable();
    this.flushText();
    return this.blocks;
  }

  parsePlain(value: string): MailContentBlock[] {
    const normalized: string = value.replace(/\r\n/g, '\n').replace(/\r/g, '\n').replace(/\0/g, '').trim();
    if (normalized.length === 0) return [];
    const result: MailContentBlock[] = [];
    const lines: string[] = normalized.split('\n');
    let paragraph: string[] = [];
    let code: string[] = [];
    let inFence: boolean = false;
    const flushParagraph = (): void => {
      const text: string = paragraph.join('\n').trim();
      if (text.length > 0 && result.length < this.maximumBlocks) {
        result.push(new MailContentBlock(MailContentBlockType.PARAGRAPH, text.substring(0, 500000)));
      }
      paragraph = [];
    };
    const flushCode = (): void => {
      const text: string = code.join('\n').replace(/^\n+|\n+$/g, '');
      if (text.length > 0 && result.length < this.maximumBlocks) {
        result.push(new MailContentBlock(MailContentBlockType.CODE, text.substring(0, 500000)));
      }
      code = [];
    };
    for (let index: number = 0; index < lines.length && result.length < this.maximumBlocks; index++) {
      const line: string = lines[index];
      if (/^\s*```/.test(line)) {
        flushParagraph();
        if (inFence) flushCode();
        inFence = !inFence;
        continue;
      }
      if (inFence) {
        code.push(line);
        continue;
      }
      const heading: RegExpMatchArray | null = line.match(/^\s*(#{1,6})\s+(.+)$/);
      const ordered: RegExpMatchArray | null = line.match(/^(\s*)(\d+)[.)]\s+(.+)$/);
      const unordered: RegExpMatchArray | null = line.match(/^(\s*)[-*+]\s+(.+)$/);
      const quote: RegExpMatchArray | null = line.match(/^\s*(>+)\s?(.*)$/);
      if (heading) {
        flushParagraph();
        result.push(new MailContentBlock(MailContentBlockType.HEADING, heading[2].trim(), heading[1].length));
      } else if (ordered) {
        flushParagraph();
        result.push(new MailContentBlock(MailContentBlockType.LIST_ITEM, ordered[3].trim(),
          this.plainListLevel(ordered[1]), '', true, Number.parseInt(ordered[2], 10)));
      } else if (unordered) {
        flushParagraph();
        result.push(new MailContentBlock(MailContentBlockType.LIST_ITEM, unordered[2].trim(),
          this.plainListLevel(unordered[1])));
      } else if (quote) {
        flushParagraph();
        result.push(new MailContentBlock(MailContentBlockType.QUOTE, quote[2], Math.min(4, quote[1].length)));
      } else if (line.trim().length === 0) {
        flushParagraph();
      } else {
        paragraph.push(line);
      }
    }
    if (inFence) flushCode();
    flushParagraph();
    return result;
  }

  private reset(): void {
    this.blocks = [];
    this.text = '';
    this.currentType = MailContentBlockType.PARAGRAPH;
    this.currentLevel = 0;
    this.quoteDepth = 0;
    this.gmailQuoteDepth = 0;
    this.listOrdered = [];
    this.listCounters = [];
    this.currentOrdered = false;
    this.currentPosition = 0;
    this.inCode = false;
    this.inTable = false;
    this.tableDepth = 0;
    this.cellText = '';
    this.row = [];
    this.rows = [];
    this.tableFlowText = '';
    this.tableFlowBlocks = [];
    this.tableHasHeader = false;
    this.tableHasBorders = false;
    this.tableIsPresentation = false;
    this.anchorUrl = '';
    this.anchorText = '';
  }

  private consumeTag(token: string): void {
    const closing: boolean = /^<\s*\//.test(token);
    const matched: RegExpMatchArray | null = token.match(/^<\s*\/?\s*([A-Za-z0-9]+)/);
    if (!matched) return;
    const name: string = matched[1].toLowerCase();
    if (name === 'br') {
      this.appendBreak();
      return;
    }
    if (name === 'hr' && !closing) {
      this.flushText();
      this.addBlock(new MailContentBlock(MailContentBlockType.DIVIDER));
      return;
    }
    if (name === 'table') {
      if (!closing && this.inTable) {
        this.tableDepth++;
        this.appendTableBreak();
      } else if (closing && this.tableDepth > 1) {
        this.tableDepth--;
        this.appendTableBreak();
      } else if (closing) {
        this.finishTable();
      } else {
        this.startTable(token);
      }
      return;
    }
    if (this.inTable) {
      this.consumeTableTag(name, closing, token);
      return;
    }
    if (name === 'img' && !closing) {
      this.addImage(token);
      return;
    }
    if (name === 'a') {
      this.consumeAnchor(token, closing);
      return;
    }
    if (name === 'div' && !closing && this.hasClass(token, 'gmail_quote')) {
      this.flushText();
      this.gmailQuoteDepth = 1;
      this.quoteDepth = Math.min(4, this.quoteDepth + 1);
      this.startText(MailContentBlockType.QUOTE, this.quoteDepth);
      return;
    }
    if (name === 'div' && this.gmailQuoteDepth > 0) {
      this.flushText();
      this.gmailQuoteDepth += closing ? -1 : 1;
      if (this.gmailQuoteDepth === 0) this.quoteDepth = Math.max(0, this.quoteDepth - 1);
      this.startText(this.quoteDepth > 0 ? MailContentBlockType.QUOTE : MailContentBlockType.PARAGRAPH,
        this.quoteDepth);
      return;
    }
    if (name === 'blockquote') {
      this.flushText();
      this.quoteDepth = closing ? Math.max(0, this.quoteDepth - 1) : Math.min(4, this.quoteDepth + 1);
      this.startText(this.quoteDepth > 0 ? MailContentBlockType.QUOTE : MailContentBlockType.PARAGRAPH,
        this.quoteDepth);
      return;
    }
    if (/^h[1-6]$/.test(name)) {
      this.flushText();
      if (!closing) this.startText(MailContentBlockType.HEADING, Number.parseInt(name.substring(1), 10));
      return;
    }
    if (name === 'ol' || name === 'ul') {
      this.flushText();
      if (closing) {
        if (this.listOrdered.length > 0) this.listOrdered.pop();
        if (this.listCounters.length > 0) this.listCounters.pop();
      } else {
        this.listOrdered.push(name === 'ol');
        this.listCounters.push(0);
      }
      return;
    }
    if (name === 'li') {
      this.flushText();
      if (!closing) {
        const counterIndex: number = this.listCounters.length - 1;
        if (counterIndex >= 0) this.listCounters[counterIndex]++;
        this.currentType = MailContentBlockType.LIST_ITEM;
        this.currentLevel = Math.max(1, this.quoteDepth + this.listOrdered.length);
        this.currentOrdered = counterIndex >= 0 ? this.listOrdered[counterIndex] : false;
        this.currentPosition = counterIndex >= 0 ? this.listCounters[counterIndex] : 0;
      }
      return;
    }
    if (name === 'pre') {
      this.flushText();
      this.inCode = !closing;
      if (!closing) this.startText(MailContentBlockType.CODE, 0);
      return;
    }
    if (this.isBlockTag(name)) {
      this.flushText();
      if (!closing) this.startText(this.quoteDepth > 0 ? MailContentBlockType.QUOTE :
        MailContentBlockType.PARAGRAPH, this.quoteDepth);
    }
  }

  private consumeText(value: string): void {
    const decoded: string = this.decodeEntities(value);
    if (this.inTable) {
      const normalized: string = this.normalizeText(decoded, false);
      this.cellText = this.joinText(this.cellText, normalized);
      this.tableFlowText = this.joinText(this.tableFlowText, normalized);
      return;
    }
    const normalized: string = this.normalizeText(decoded, this.inCode);
    if (normalized.length === 0) return;
    this.text = this.joinText(this.text, normalized);
    if (this.anchorUrl.length > 0) this.anchorText = this.joinText(this.anchorText, normalized);
  }

  private consumeAnchor(token: string, closing: boolean): void {
    if (!closing) {
      this.anchorUrl = this.attribute(token, 'href');
      this.anchorText = '';
      return;
    }
    if (/^https?:\/\//i.test(this.anchorUrl) && this.isSafeLink(this.anchorUrl) &&
      this.anchorUrl !== this.anchorText.trim()) {
      this.text = this.joinText(this.text, `(${this.anchorUrl})`);
    }
    this.anchorUrl = '';
    this.anchorText = '';
  }

  private startTable(token: string): void {
    this.flushText();
    this.inTable = true;
    this.tableDepth = 1;
    this.cellText = '';
    this.row = [];
    this.rows = [];
    this.tableFlowText = '';
    this.tableFlowBlocks = [];
    this.tableHasHeader = false;
    this.tableHasBorders = this.hasVisibleBorder(token);
    this.tableIsPresentation = this.attribute(token, 'role').toLowerCase() === 'presentation';
  }

  private consumeTableTag(name: string, closing: boolean, token: string): void {
    if ((name === 'td' || name === 'th') && !closing) {
      this.flushTableFlowText();
      this.cellText = '';
      if (name === 'th') this.tableHasHeader = true;
      if (this.hasVisibleBorder(token)) this.tableHasBorders = true;
    } else if ((name === 'td' || name === 'th') && closing) {
      const cell: string = this.cellText.trim();
      if (cell.length > 0 || this.row.length > 0) this.row.push(cell);
      this.cellText = '';
      this.flushTableFlowText();
    } else if (name === 'br') {
      this.cellText += '\n';
      if (!this.tableFlowText.endsWith('\n')) this.tableFlowText += '\n';
    } else if (name === 'img' && !closing) {
      this.flushTableFlowText();
      const url: string = this.normalizeImageUrl(this.attribute(token, 'src'));
      const alt: string = this.attribute(token, 'alt');
      if (alt.length > 0) this.cellText = this.joinText(this.cellText, alt);
      if (this.isSafeImage(url)) {
        this.addTableFlowBlock(new MailContentBlock(MailContentBlockType.IMAGE, alt, 0, url));
      }
    } else if ((name === 'p' || name === 'div' || name === 'section' || name === 'li') && closing) {
      this.appendTableBreak();
      this.flushTableFlowText();
    } else if (name === 'li' && !closing) {
      this.cellText += this.cellText.length > 0 ? '\n• ' : '• ';
      this.flushTableFlowText();
    } else if (name === 'tr' && closing) {
      if (this.cellText.trim().length > 0) this.row.push(this.cellText.trim());
      if (this.row.length > 0) this.rows.push(this.row);
      this.cellText = '';
      this.row = [];
      this.flushTableFlowText();
    }
  }

  private finishTable(): void {
    if (!this.inTable) return;
    if (this.cellText.trim().length > 0) this.row.push(this.cellText.trim());
    if (this.row.length > 0) this.rows.push(this.row);
    this.flushTableFlowText();
    if (this.isDataTable()) {
      if (this.rows.length > 0) this.addBlock(new MailContentBlock(MailContentBlockType.TABLE, '', 0, '',
        false, 0, this.rows));
      for (let index: number = 0; index < this.tableFlowBlocks.length; index++) {
        const block: MailContentBlock = this.tableFlowBlocks[index];
        if (block.type === MailContentBlockType.IMAGE) this.addBlock(block);
      }
    } else {
      for (let index: number = 0; index < this.tableFlowBlocks.length; index++) {
        this.addBlock(this.tableFlowBlocks[index]);
      }
    }
    this.inTable = false;
    this.tableDepth = 0;
    this.cellText = '';
    this.row = [];
    this.rows = [];
    this.tableFlowText = '';
    this.tableFlowBlocks = [];
    this.tableHasHeader = false;
    this.tableHasBorders = false;
    this.tableIsPresentation = false;
  }

  private flushTableFlowText(): void {
    const value: string = this.tableFlowText.trim();
    if (value.length > 0) {
      this.addTableFlowBlock(new MailContentBlock(MailContentBlockType.PARAGRAPH,
        value.substring(0, 500000)));
    }
    this.tableFlowText = '';
  }

  private addTableFlowBlock(block: MailContentBlock): void {
    if (this.tableFlowBlocks.length < this.maximumBlocks) this.tableFlowBlocks.push(block);
  }

  private isDataTable(): boolean {
    if (this.tableIsPresentation || this.rows.length === 0) return false;
    if (this.tableHasHeader || this.tableHasBorders) return true;
    if (this.rows.length < 2) return false;
    const columns: number = this.rows[0].length;
    if (columns < 2) return false;
    for (let index: number = 1; index < this.rows.length; index++) {
      if (this.rows[index].length !== columns) return false;
    }
    return true;
  }

  private hasVisibleBorder(token: string): boolean {
    const border: string = this.attribute(token, 'border');
    if (border.length > 0 && border !== '0') return true;
    const style: string = this.attribute(token, 'style').toLowerCase();
    return /(?:^|;)\s*border(?:-(?:top|right|bottom|left))?\s*:\s*(?!0(?:px)?(?:\s|;|$)|none)/i.test(style);
  }

  private plainListLevel(indentation: string): number {
    const spaces: number = indentation.replace(/\t/g, '    ').length;
    return Math.min(5, Math.floor(spaces / 2) + 1);
  }

  private addImage(token: string): void {
    const url: string = this.normalizeImageUrl(this.attribute(token, 'src'));
    if (!this.isSafeImage(url)) return;
    this.flushText();
    this.addBlock(new MailContentBlock(MailContentBlockType.IMAGE, this.attribute(token, 'alt'), 0, url));
  }

  private flushText(): void {
    const value: string = this.text.trim();
    if (value.length > 0) {
      const ordered: boolean = this.currentType === MailContentBlockType.LIST_ITEM && this.currentOrdered;
      this.addBlock(new MailContentBlock(this.currentType, value.substring(0, 500000), this.currentLevel, '',
        ordered, ordered ? this.currentPosition : 0));
    }
    this.text = '';
    this.currentType = this.quoteDepth > 0 ? MailContentBlockType.QUOTE : MailContentBlockType.PARAGRAPH;
    this.currentLevel = this.quoteDepth;
    this.currentOrdered = false;
    this.currentPosition = 0;
  }

  private startText(type: MailContentBlockType, level: number): void {
    this.currentType = type;
    this.currentLevel = level;
  }

  private addBlock(block: MailContentBlock): void {
    if (this.blocks.length < this.maximumBlocks) this.blocks.push(block);
  }

  private appendBreak(): void {
    if (this.inTable) {
      this.cellText += '\n';
    } else if (!this.text.endsWith('\n')) {
      this.text += '\n';
    }
  }

  private appendTableBreak(): void {
    if (this.cellText.length > 0 && !this.cellText.endsWith('\n')) this.cellText += '\n';
  }

  private normalizeText(value: string, preserveWhitespace: boolean): string {
    if (preserveWhitespace) return value.replace(/\r\n/g, '\n').replace(/\r/g, '\n');
    return value.replace(/[\r\n\t ]+/g, ' ');
  }

  private joinText(existing: string, value: string): string {
    if (existing.length === 0 || value.length === 0 || existing.endsWith('\n') || value.startsWith('\n') ||
      /\s$/.test(existing) || /^\s/.test(value)) return existing + value;
    return `${existing} ${value}`;
  }

  private isBlockTag(name: string): boolean {
    return ['p', 'div', 'section', 'article', 'header', 'footer', 'main', 'center', 'address', 'figure']
      .includes(name);
  }

  private hasClass(token: string, className: string): boolean {
    const value: string = this.attribute(token, 'class');
    return value.split(/\s+/).includes(className);
  }

  private attribute(token: string, name: string): string {
    const expression: RegExp = new RegExp(`\\s${name}\\s*=\\s*(?:"([^"]*)"|'([^']*)'|([^\\s>]+))`, 'i');
    const matched: RegExpMatchArray | null = token.match(expression);
    return matched ? this.decodeEntities(matched[1] ?? matched[2] ?? matched[3] ?? '').trim() : '';
  }

  private isSafeLink(value: string): boolean {
    return /^(?:https?:\/\/|mailto:|tel:)/i.test(value);
  }

  private isSafeImage(value: string): boolean {
    return /^https?:\/\//i.test(value) || /^file:\/\//i.test(value) || /^data:image\//i.test(value) ||
      /^cid:/i.test(value);
  }

  private normalizeImageUrl(value: string): string {
    if (value.startsWith('//')) return `https:${value}`;
    return value;
  }

  private decodeEntities(value: string): string {
    return value.replace(/&(?:zwnj|zwj|ZeroWidthSpace);/gi, '')
      .replace(/[\u200B-\u200D\uFEFF]/g, '')
      .replace(/&nbsp;|&ensp;|&emsp;/gi, ' ').replace(/&lt;/gi, '<').replace(/&gt;/gi, '>')
      .replace(/&amp;/gi, '&').replace(/&quot;/gi, '"').replace(/&apos;/gi, "'")
      .replace(/&copy;/gi, '©').replace(/&reg;/gi, '®').replace(/&trade;/gi, '™')
      .replace(/&ndash;/gi, '–').replace(/&mdash;/gi, '—').replace(/&hellip;/gi, '…')
      .replace(/&bull;/gi, '•').replace(/&middot;/gi, '·')
      .replace(/&lsquo;|&rsquo;/gi, "'").replace(/&ldquo;|&rdquo;/gi, '"')
      .replace(/&laquo;/gi, '«').replace(/&raquo;/gi, '»')
      .replace(/&#(\d+);/g, (_whole: string, decimal: string): string =>
        String.fromCodePoint(Number.parseInt(decimal, 10)))
      .replace(/&#x([0-9a-f]+);/gi, (_whole: string, hexadecimal: string): string =>
        String.fromCodePoint(Number.parseInt(hexadecimal, 16)));
  }
}
