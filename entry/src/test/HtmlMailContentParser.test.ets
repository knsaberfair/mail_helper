import { describe, expect, it } from '@ohos/hypium';
import { MailContentBlockType } from '../main/ets/model/MailModels';
import { HtmlMailContentParser } from '../main/ets/service/HtmlMailContentParser';
import { MimeBodyParser } from '../main/ets/service/MimeBodyParser';

export default function htmlMailContentParserTest(): void {
  describe('HtmlMailContentParser', () => {
    it('parses semantic content blocks', 0, () => {
      const parser: HtmlMailContentParser = new HtmlMailContentParser();
      const blocks = parser.parse(
        '<h2>标题</h2><p>正文</p><blockquote>引用</blockquote>' +
        '<ol><li>第一项</li></ol><pre>const value = 1;</pre>' +
        '<table border="1"><tr><th>名称</th><th>值</th></tr><tr><td>A</td><td>1</td></tr></table>' +
        '<img src="//example.com/photo.png" alt="图片">');
      expect(blocks.some(block => block.type === MailContentBlockType.HEADING)).assertTrue();
      expect(blocks.some(block => block.type === MailContentBlockType.QUOTE)).assertTrue();
      expect(blocks.some(block => block.type === MailContentBlockType.LIST_ITEM && block.ordered)).assertTrue();
      expect(blocks.some(block => block.type === MailContentBlockType.CODE)).assertTrue();
      expect(blocks.some(block => block.type === MailContentBlockType.TABLE && block.rows.length === 2)).assertTrue();
      expect(blocks.some(block => block.type === MailContentBlockType.IMAGE &&
        block.url === 'https://example.com/photo.png')).assertTrue();
    });

    it('flattens presentation tables without losing images', 0, () => {
      const parser: HtmlMailContentParser = new HtmlMailContentParser();
      const blocks = parser.parse(
        '<table role="presentation"><tr><td>欢迎使用</td></tr>' +
        '<tr><td><img src="cid:logo" alt="Logo"></td></tr></table>');
      expect(blocks.some(block => block.type === MailContentBlockType.TABLE)).assertFalse();
      expect(blocks.some(block => block.type === MailContentBlockType.PARAGRAPH &&
        block.text === '欢迎使用')).assertTrue();
      expect(blocks.some(block => block.type === MailContentBlockType.IMAGE && block.url === 'cid:logo')).assertTrue();
    });

    it('resolves named inline MIME images', 0, () => {
      const parser: MimeBodyParser = new MimeBodyParser();
      const parsed = parser.parse('Content-Type: multipart/related; boundary="mail-boundary"',
        '--mail-boundary\r\nContent-Type: text/html; charset=utf-8\r\n\r\n<p>正文</p><img src="cid:logo">\r\n' +
        '--mail-boundary\r\nContent-Type: image/png; name="logo.png"\r\n' +
        'Content-ID: <logo>\r\nContent-Transfer-Encoding: base64\r\n\r\naGVsbG8=\r\n' +
        '--mail-boundary--');
      expect(parsed.contentBlocks.some(block => block.type === MailContentBlockType.IMAGE &&
        block.url.startsWith('data:image/png;base64,'))).assertTrue();
      expect(parsed.attachments.length).assertEqual(0);
    });
  });
}
