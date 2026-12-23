import { util } from '@kit.ArkTS';
import { MailContentBlock } from '../model/MailModels';
import { HtmlMailContentParser } from './HtmlMailContentParser';
import { MimeHeaderDecoder } from './MimeHeaderDecoder';

export class MimeAttachmentContent {
  name: string;
  mimeType: string;
  content: Uint8Array;
  contentId: string;
  isInline: boolean;
  partId: string;
  size: number;

  constructor(name: string, mimeType: string, content: Uint8Array,
    contentId: string = '', isInline: boolean = false, partId: string = '', size: number = 0) {
    this.name = name;
    this.mimeType = mimeType;
    this.content = content;
    this.contentId = contentId;
    this.isInline = isInline;
    this.partId = partId;
    this.size = size;
  }
}

class MimeTextResult {
  plainText: string;
  htmlText: string;
  hasAttachments: boolean;
  attachments: MimeAttachmentContent[];
  contentBlocks: MailContentBlock[];
  isHtml: boolean;

  constructor(plainText: string = '', htmlText: string = '', hasAttachments: boolean = false,
    attachments: MimeAttachmentContent[] = [], contentBlocks: MailContentBlock[] = [], isHtml: boolean = false) {
    this.plainText = plainText;
    this.htmlText = htmlText;
    this.hasAttachments = hasAttachments;
    this.attachments = attachments;
    this.contentBlocks = contentBlocks;
    this.isHtml = isHtml;
  }
}

export class MimeBodyContent {
  plainText: string;
  htmlText: string;
  hasAttachments: boolean;
  attachments: MimeAttachmentContent[];
  contentBlocks: MailContentBlock[];

  constructor(plainText: string = '', htmlText: string = '', hasAttachments: boolean = false,
    attachments: MimeAttachmentContent[] = [], contentBlocks: MailContentBlock[] = []) {
    this.plainText = plainText;
    this.htmlText = htmlText;
    this.hasAttachments = hasAttachments;
    this.attachments = attachments;
    this.contentBlocks = contentBlocks;
  }
}

export class MimeBodyParser {
  private base64: util.Base64Helper = new util.Base64Helper();
  private encoder: util.TextEncoder = new util.TextEncoder();
  private headerDecoder: MimeHeaderDecoder = new MimeHeaderDecoder();
  private contentParser: HtmlMailContentParser = new HtmlMailContentParser();
  private attachmentSequence: number = 0;

  parse(headers: string, body: string): MimeBodyContent {
    this.attachmentSequence = 0;
    const result: MimeTextResult = this.parseEntity(headers, body, 0, '');
    const blocks: MailContentBlock[] = this.resolveInlineImages(result.contentBlocks, result.attachments);
    const downloadable: MimeAttachmentContent[] = result.attachments.filter(
      (attachment: MimeAttachmentContent) => !attachment.isInline);
    if (result.plainText.length > 0 || blocks.length > 0) {
      return new MimeBodyContent(result.plainText, result.htmlText, result.hasAttachments, downloadable, blocks);
    }
    if (result.hasAttachments) {
      return new MimeBodyContent('', result.htmlText, true, downloadable, []);
    }
    if (this.looksLikeHtml(body)) {
      return new MimeBodyContent(this.cleanHtml(body), body.substring(0, 2000000), result.hasAttachments,
        downloadable, this.contentParser.parse(body));
    }
    const plain: string = this.cleanPlain(body);
    return new MimeBodyContent(plain, '', result.hasAttachments, downloadable,
      this.contentParser.parsePlain(plain));
  }

  isDownloadableAttachment(headers: string): boolean {
    const contentTypeValue: string = this.headerValue(headers, 'Content-Type');
    const dispositionValue: string = this.headerValue(headers, 'Content-Disposition');
    return this.isAttachment(contentTypeValue, dispositionValue.toLowerCase());
  }

  parseAttachmentPart(headers: string, body: string, fallbackName: string, partId: string): MimeAttachmentContent {
    const contentTypeValue: string = this.headerValue(headers, 'Content-Type');
    const dispositionValue: string = this.headerValue(headers, 'Content-Disposition');
    const parsedName: string = this.attachmentName(contentTypeValue, dispositionValue);
    const name: string = parsedName.startsWith('附件-') && fallbackName.length > 0 ? fallbackName : parsedName;
    const mediaType: string = this.mediaType(contentTypeValue);
    const contentId: string = this.normalizeContentId(this.headerValue(headers, 'Content-ID') ||
      this.headerValue(headers, 'Content-Location'));
    return new MimeAttachmentContent(name, mediaType, this.decodeAttachment(body, headers), contentId,
      dispositionValue.toLowerCase().includes('inline'), partId);
  }

  private parseEntity(headers: string, body: string, depth: number, partId: string): MimeTextResult {
    if (depth > 8) {
      return new MimeTextResult();
    }
    const contentTypeValue: string = this.headerValue(headers, 'Content-Type');
    const contentType: string = contentTypeValue.toLowerCase();
    const dispositionValue: string = this.headerValue(headers, 'Content-Disposition');
    const disposition: string = dispositionValue.toLowerCase();
    const mediaType: string = this.mediaType(contentTypeValue);
    const contentId: string = this.normalizeContentId(this.headerValue(headers, 'Content-ID') ||
      this.headerValue(headers, 'Content-Location'));
    if (mediaType.startsWith('image/') && !disposition.includes('attachment') &&
      (disposition.includes('inline') || contentId.length > 0)) {
      const inline: MimeAttachmentContent = new MimeAttachmentContent(
        this.attachmentName(contentTypeValue, dispositionValue), mediaType,
        this.decodeAttachment(body, headers), contentId, true, partId.length > 0 ? partId : '1');
      return new MimeTextResult('', '', false, [inline]);
    }
    if (this.isAttachment(contentTypeValue, disposition)) {
      const attachment: MimeAttachmentContent = new MimeAttachmentContent(
        this.attachmentName(contentTypeValue, dispositionValue), mediaType,
        this.decodeAttachment(body, headers), '', false, partId.length > 0 ? partId : '1');
      return new MimeTextResult('', '', true, [attachment]);
    }
    if (contentType.startsWith('multipart/')) {
      const boundary: string = this.boundary(contentTypeValue);
      if (boundary.length === 0) {
        return new MimeTextResult();
      }
      return this.parseMultipart(body, boundary, depth + 1, partId);
    }
    if (contentType.startsWith('message/rfc822')) {
      const decodedMessage: string = this.decodeContent(body, headers);
      const separator: number = this.headerSeparator(decodedMessage);
      if (separator >= 0) {
        const skip: number = decodedMessage.substring(separator, separator + 4) === '\r\n\r\n' ? 4 : 2;
        const nestedPartId: string = partId.length > 0 ? `${partId}.1` : '1';
        return this.parseEntity(decodedMessage.substring(0, separator), decodedMessage.substring(separator + skip),
          depth + 1, nestedPartId);
      }
      return new MimeTextResult();
    }
    if (contentType.startsWith('text/plain') || contentType.length === 0) {
      const decodedPlain: string = this.decodeContent(body, headers);
      if (this.looksLikeHtml(decodedPlain)) {
        return new MimeTextResult(this.cleanHtml(decodedPlain), decodedPlain.substring(0, 2000000), false, [],
          this.contentParser.parse(decodedPlain), true);
      }
      const plain: string = this.cleanPlain(decodedPlain);
      return new MimeTextResult(plain, '', false, [], this.contentParser.parsePlain(plain));
    }
    if (contentType.startsWith('text/html')) {
      const decodedHtml: string = this.decodeContent(body, headers);
      return new MimeTextResult(this.cleanHtml(decodedHtml), decodedHtml.substring(0, 2000000), false, [],
        this.contentParser.parse(decodedHtml), true);
    }
    return new MimeTextResult();
  }

  private parseMultipart(body: string, boundary: string, depth: number, parentPartId: string): MimeTextResult {
    const rawParts: string[] = body.split(`--${boundary}`);
    let plainText: string = '';
    let htmlText: string = '';
    let hasAttachments: boolean = false;
    let attachments: MimeAttachmentContent[] = [];
    let contentBlocks: MailContentBlock[] = [];
    let isHtml: boolean = false;
    let partNumber: number = 0;
    for (let index: number = 1; index < rawParts.length; index++) {
      let part: string = rawParts[index];
      if (part.startsWith('--')) {
        break;
      }
      part = part.replace(/^\r?\n/, '').replace(/\r?\n$/, '');
      const separator: number = this.headerSeparator(part);
      if (separator < 0) {
        continue;
      }
      partNumber++;
      const skip: number = part.substring(separator, separator + 4) === '\r\n\r\n' ? 4 : 2;
      const partId: string = parentPartId.length > 0 ? `${parentPartId}.${partNumber}` : `${partNumber}`;
      const candidate: MimeTextResult = this.parseEntity(part.substring(0, separator),
        part.substring(separator + skip), depth, partId);
      if (plainText.length === 0 && candidate.plainText.length > 0) plainText = candidate.plainText;
      if (htmlText.length === 0 && candidate.htmlText.length > 0) htmlText = candidate.htmlText;
      if (candidate.isHtml && candidate.contentBlocks.length > 0) {
        contentBlocks = candidate.contentBlocks;
        isHtml = true;
      } else if (!isHtml && contentBlocks.length === 0 && candidate.contentBlocks.length > 0) {
        contentBlocks = candidate.contentBlocks;
      }
      if (candidate.hasAttachments) hasAttachments = true;
      if (candidate.attachments.length > 0) attachments = attachments.concat(candidate.attachments);
    }
    return new MimeTextResult(plainText, htmlText, hasAttachments, attachments, contentBlocks, isHtml);
  }

  private resolveInlineImages(blocks: MailContentBlock[], attachments: MimeAttachmentContent[]): MailContentBlock[] {
    const result: MailContentBlock[] = [];
    for (let index: number = 0; index < blocks.length; index++) {
      const block: MailContentBlock = blocks[index];
      if (block.url.toLowerCase().startsWith('cid:')) {
        const contentId: string = this.normalizeContentId(block.url.substring(4));
        const inline: MimeAttachmentContent | undefined = attachments.find(
          (attachment: MimeAttachmentContent) => attachment.isInline && attachment.contentId === contentId);
        if (inline && inline.content.byteLength > 0 && inline.content.byteLength <= 2 * 1024 * 1024) {
          const encoded: string = this.base64.encodeToStringSync(inline.content);
          result.push(new MailContentBlock(block.type, block.text, block.level,
            `data:${inline.mimeType};base64,${encoded}`, block.ordered, block.position, block.rows));
          continue;
        }
      }
      result.push(block);
    }
    return result;
  }

  private normalizeContentId(value: string): string {
    return value.trim().replace(/^cid:/i, '').replace(/^<|>$/g, '').toLowerCase();
  }

  private attachmentName(contentType: string, disposition: string): string {
    const encoded: string = this.parameter(disposition, 'filename', true) ||
      this.parameter(contentType, 'name', true);
    const plain: string = this.parameter(disposition, 'filename', false) ||
      this.parameter(contentType, 'name', false);
    const value: string = encoded.length > 0 ? this.decodeExtendedParameter(encoded) : plain;
    const decoded: string = this.headerDecoder.decode(value).replace(/[\\/]/g, '_').trim();
    this.attachmentSequence++;
    return decoded.length > 0 ? decoded : `附件-${this.attachmentSequence}`;
  }

  private parameter(value: string, name: string, extended: boolean): string {
    const suffix: string = extended ? '\\*' : '';
    const expression: RegExp = new RegExp(
      `(?:^|;)\\s*${name}${suffix}\\s*=\\s*(?:"([^"]*)"|([^;\\s]+))`, 'i');
    const matched: RegExpMatchArray | null = value.match(expression);
    return matched ? (matched[1] ?? matched[2] ?? '').trim() : '';
  }

  private decodeExtendedParameter(value: string): string {
    const matched: RegExpMatchArray | null = value.match(/^([^']*)'[^']*'(.*)$/);
    const encoded: string = matched ? matched[2] : value;
    try {
      return decodeURIComponent(encoded);
    } catch (_error) {
      return encoded;
    }
  }

  private mediaType(contentType: string): string {
    const value: string = contentType.split(';')[0].trim().toLowerCase();
    return value.length > 0 ? value : 'application/octet-stream';
  }

  private decodeAttachment(body: string, headers: string): Uint8Array {
    const transferEncoding: string = this.headerValue(headers, 'Content-Transfer-Encoding').toLowerCase();
    if (transferEncoding.includes('base64')) {
      try {
        return this.base64.decodeSync(body.replace(/\s+/g, ''));
      } catch (_error) {
        return new Uint8Array(0);
      }
    }
    if (transferEncoding.includes('quoted-printable')) {
      return this.quotedPrintableBytes(body);
    }
    return this.encoder.encodeInto(body.replace(/\r?\n$/, ''));
  }

  private isAttachment(contentType: string, disposition: string): boolean {
    if (disposition.includes('attachment')) {
      return true;
    }
    if (disposition.includes('inline')) {
      return false;
    }
    return /(?:filename|name)\s*=\s*(?:"[^"]+"|[^;\s]+)/i.test(`${disposition};${contentType}`) &&
      !contentType.toLowerCase().startsWith('text/');
  }

  private headerSeparator(value: string): number {
    const windows: number = value.indexOf('\r\n\r\n');
    return windows >= 0 ? windows : value.indexOf('\n\n');
  }

  private headerValue(headers: string, name: string): string {
    const unfolded: string = headers.replace(/\r?\n[ \t]+/g, ' ');
    const expression: RegExp = new RegExp(`(?:^|\\r?\\n)${name}:\\s*([^\\r\\n]*)`, 'i');
    const matched: RegExpMatchArray | null = unfolded.match(expression);
    return matched ? matched[1].trim() : '';
  }

  private boundary(contentType: string): string {
    const matched: RegExpMatchArray | null = contentType.match(/boundary\s*=\s*(?:"([^"]+)"|([^;\s]+))/i);
    return matched ? (matched[1] ?? matched[2] ?? '').trim() : '';
  }

  private decodeContent(body: string, headers: string): string {
    const transferEncoding: string = this.headerValue(headers, 'Content-Transfer-Encoding').toLowerCase();
    const charset: string = this.charset(this.headerValue(headers, 'Content-Type'));
    if (transferEncoding.includes('base64')) {
      try {
        const encoded: string = body.replace(/\s+/g, '');
        return this.decodeBytes(this.base64.decodeSync(encoded), charset);
      } catch (_error) {
        return body;
      }
    }
    if (transferEncoding.includes('quoted-printable')) {
      return this.decodeBytes(this.quotedPrintableBytes(body), charset);
    }
    return body;
  }

  private charset(contentType: string): string {
    const matched: RegExpMatchArray | null = contentType.match(/charset\s*=\s*(?:"([^"]+)"|([^;\s]+))/i);
    return matched ? (matched[1] ?? matched[2] ?? 'utf-8').trim().toLowerCase() : 'utf-8';
  }

  private decodeBytes(bytes: Uint8Array, charset: string): string {
    const normalized: string = charset === 'utf8' ? 'utf-8' : charset;
    try {
      return new util.TextDecoder(normalized).decodeToString(bytes);
    } catch (_error) {
      return new util.TextDecoder('utf-8').decodeToString(bytes);
    }
  }

  private quotedPrintableBytes(value: string): Uint8Array {
    const bytes: number[] = [];
    for (let index: number = 0; index < value.length;) {
      if (value[index] === '=' && value.substring(index, index + 3) === '=\r\n') {
        index += 3;
        continue;
      }
      if (value[index] === '=' && value.substring(index, index + 2) === '=\n') {
        index += 2;
        continue;
      }
      const hex: string = value.substring(index + 1, index + 3);
      if (value[index] === '=' && /^[0-9A-Fa-f]{2}$/.test(hex)) {
        bytes.push(Number.parseInt(hex, 16));
        index += 3;
        continue;
      }
      const encoded: Uint8Array = this.encoder.encodeInto(value[index]);
      for (let byteIndex: number = 0; byteIndex < encoded.length; byteIndex++) {
        bytes.push(encoded[byteIndex]);
      }
      index++;
    }
    return new Uint8Array(bytes);
  }

  private looksLikeHtml(value: string): boolean {
    return /<(?:!doctype|html|head|body|style|div|table|p|br)\b/i.test(value);
  }

  private cleanPlain(value: string): string {
    return this.decodeHtmlEntities(value.replace(/\r\n/g, '\n').replace(/\r/g, '\n').replace(/\0/g, ''))
      .split('\n').map((line: string) => line.replace(/[ \t]+$/g, ''))
      .join('\n').replace(/\n{4,}/g, '\n\n\n').trim().substring(0, 500000);
  }

  private cleanHtml(value: string): string {
    let body: string = value
      .replace(/<head\b[\s\S]*?<\/head>/gi, ' ')
      .replace(/<style\b[\s\S]*?<\/style>/gi, ' ')
      .replace(/<script\b[\s\S]*?<\/script>/gi, ' ')
      .replace(/<\/?(?:head|style|script)\b[^>]*>/gi, ' ')
      .replace(/<!--?[\s\S]*?-->/g, ' ')
      .replace(/<(?:br|hr)\s*\/?>/gi, '\n')
      .replace(/<\/(?:p|div|section|article|header|footer|tr|h[1-6]|blockquote)>/gi, '\n')
      .replace(/<li\b[^>]*>/gi, '\n• ')
      .replace(/<\/li>/gi, '')
      .replace(/<[^>]+>/g, ' ');
    body = this.decodeHtmlEntities(body).replace(/\r/g, '')
      .replace(/[ \t]+/g, ' ').replace(/ *\n */g, '\n').replace(/\n{3,}/g, '\n\n');
    return body.trim().substring(0, 500000);
  }

  private decodeHtmlEntities(value: string): string {
    return value.replace(/&(?:zwnj|zwj|ZeroWidthSpace);/gi, '')
      .replace(/[\u200B-\u200D\uFEFF]/g, '')
      .replace(/&nbsp;/gi, ' ').replace(/&lt;/gi, '<').replace(/&gt;/gi, '>')
      .replace(/&amp;/gi, '&').replace(/&quot;/gi, '"').replace(/&apos;/gi, "'")
      .replace(/&copy;/gi, '©').replace(/&reg;/gi, '®').replace(/&trade;/gi, '™')
      .replace(/&ndash;/gi, '–').replace(/&mdash;/gi, '—').replace(/&hellip;/gi, '…')
      .replace(/&bull;/gi, '•').replace(/&middot;/gi, '·')
      .replace(/&lsquo;|&rsquo;/gi, "'").replace(/&ldquo;|&rdquo;/gi, '"')
      .replace(/&#(\d+);/g, (_whole: string, decimal: string): string =>
        String.fromCodePoint(Number.parseInt(decimal, 10)))
      .replace(/&#x([0-9a-f]+);/gi, (_whole: string, hexadecimal: string): string =>
        String.fromCodePoint(Number.parseInt(hexadecimal, 16)));
  }
}
