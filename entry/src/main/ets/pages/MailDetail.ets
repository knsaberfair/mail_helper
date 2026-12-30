import { common, Want } from '@kit.AbilityKit';
import { fileIo, picker } from '@kit.CoreFileKit';
import { LocalMailRepository } from '../data/LocalMailRepository';
import { EmailAccount, MailAddress, MailAttachment, MailContentBlock, MailContentBlockType, MailFolder,
  MailMessage } from '../model/MailModels';
import { ThunderbirdTheme } from '../theme/ThunderbirdTheme';
import { AccountSyncResult, MailAccountSyncService } from '../service/MailAccountSyncService';
import { HtmlMailContentParser } from '../service/HtmlMailContentParser';
import { describeError } from '../service/ErrorFormatter';

interface MailDetailParams {
  mailId: string;
}

@Entry
@Component
struct MailDetail {
  private repository: LocalMailRepository = LocalMailRepository.shared();
  private syncService: MailAccountSyncService = new MailAccountSyncService(this.repository);
  private contentParser: HtmlMailContentParser = new HtmlMailContentParser();
  @State private message?: MailMessage = undefined;
  @State private showRecipientDetails: boolean = false;
  @State private attachments: MailAttachment[] = [];
  @State private ccRecipients: MailAddress[] = [];
  @State private actionInProgress: boolean = false;
  @State private openingAttachmentId: string = '';
  @State private exportingAttachmentId: string = '';
  @State private remoteImages: boolean = false;
  @State private showQuotedHistory: boolean = false;
  @State private loadingBody: boolean = false;
  @State private bodyLoadError: string = '';

  aboutToAppear(): void {
    const params: MailDetailParams = this.getUIContext().getRouter().getParams() as MailDetailParams;
    this.loadMessage(params.mailId);
  }

  private async loadMessage(messageId: string): Promise<void> {
    this.showQuotedHistory = false;
    let loaded: MailMessage | undefined = await this.repository.getMessage(messageId);
    this.message = loaded;
    this.bodyLoadError = '';
    if (loaded) {
      this.loadingBody = true;
      try {
        loaded = await this.syncService.ensureMessageBody(loaded);
      } catch (error) {
        this.bodyLoadError = `正文加载失败：${describeError(error)}`;
      } finally {
        this.loadingBody = false;
      }
    }
    if (loaded && loaded.contentBlocks.length === 0) {
      if (loaded.htmlBody.trim().length > 0) {
        loaded.contentBlocks = this.contentParser.parse(loaded.htmlBody);
      } else if (loaded.plainBody.trim().length > 0) {
        loaded.contentBlocks = this.contentParser.parsePlain(loaded.plainBody);
      }
    }
    this.message = loaded;
    this.attachments = await this.repository.listAttachments(messageId);
    this.ccRecipients = await this.repository.listMessageAddresses(messageId, 'cc');
    this.remoteImages = (await this.repository.getSetting('remote_images', 'false')) === 'true';
    if (loaded && this.attachments.some((attachment: MailAttachment) => attachment.size <= 0)) {
      try {
        this.attachments = await this.syncService.refreshAttachmentMetadata(loaded, this.attachments);
      } catch (_error) {
        // Keep the detail page usable while offline; metadata will be retried next time.
      }
    }
  }

  private contentBlocks(): MailContentBlock[] {
    return this.message?.contentBlocks ?? [];
  }

  private displayText(value: string): string {
    return value.replace(/&(?:zwnj|zwj|ZeroWidthSpace);/gi, '')
      .replace(/[\u200B-\u200D\uFEFF]/g, '').trim();
  }

  private hasVisibleBlockContent(block: MailContentBlock): boolean {
    if (block.type === MailContentBlockType.IMAGE || block.type === MailContentBlockType.DIVIDER ||
      block.type === MailContentBlockType.TABLE) return true;
    return this.displayText(block.text).length > 0;
  }

  private quotedHistoryStart(): number {
    const blocks: MailContentBlock[] = this.contentBlocks();
    const replySubject: boolean = /^(?:re|回复|答复)\s*[:：]/i.test(this.message?.subject.trim() ?? '');
    for (let index: number = 0; index < blocks.length; index++) {
      if (this.isReplyHeader(blocks[index].text) ||
        (replySubject && blocks[index].type === MailContentBlockType.QUOTE)) {
        return index;
      }
    }
    return -1;
  }

  private primaryContentBlocks(): MailContentBlock[] {
    const start: number = this.quotedHistoryStart();
    const blocks: MailContentBlock[] = start < 0 ? this.contentBlocks() : this.contentBlocks().slice(0, start);
    return blocks.filter((block: MailContentBlock) => this.hasVisibleBlockContent(block));
  }

  private quotedHistoryBlocks(): MailContentBlock[] {
    const start: number = this.quotedHistoryStart();
    return start < 0 ? [] : this.contentBlocks().slice(start)
      .filter((block: MailContentBlock) => this.hasVisibleBlockContent(block));
  }

  private isReplyHeader(value: string): boolean {
    const text: string = value.trim();
    return /^On\s[\s\S]+wrote:\s*$/i.test(text) || /^在[\s\S]+写道[：:]\s*$/.test(text) ||
      /^-{2,}\s*(?:Original Message|原始邮件|转发邮件)\s*-{2,}$/i.test(text);
  }

  private cleanQuotedText(value: string): string {
    return this.displayText(value.replace(/\s*\(mailto:[^)]+\)/gi, '').replace(/[ \t]+\n/g, '\n'));
  }

  private hasRemoteContentImages(): boolean {
    const blocks: MailContentBlock[] = this.contentBlocks();
    return blocks.some((block: MailContentBlock) =>
      block.type === MailContentBlockType.IMAGE && /^https?:\/\//i.test(block.url));
  }

  private headingSize(level: number): number {
    if (level <= 1) return 24;
    if (level === 2) return 22;
    if (level === 3) return 20;
    return 18;
  }

  private tableColumnCount(block: MailContentBlock): number {
    let count: number = 1;
    for (let index: number = 0; index < block.rows.length; index++) {
      count = Math.max(count, block.rows[index].length);
    }
    return count;
  }

  private tableCellWidth(block: MailContentBlock): number {
    const columns: number = this.tableColumnCount(block);
    if (columns === 1) return 300;
    if (columns === 2) return 160;
    return 132;
  }

  private tableWidth(block: MailContentBlock): number {
    return Math.max(320, this.tableColumnCount(block) * this.tableCellWidth(block));
  }

  private async archive(): Promise<void> {
    await this.moveTo(MailFolder.ARCHIVE, '邮件已归档');
  }

  private async remove(): Promise<void> {
    if (!this.message || this.actionInProgress) return;
    this.actionInProgress = true;
    try {
      await this.repository.deleteMessages([this.message.id]);
      this.showToast('邮件已移至垃圾箱');
      await this.pushCurrentAccountOperations();
      this.getUIContext().getRouter().back();
    } catch (error) {
      this.showToast(`删除失败：${error}`);
    } finally {
      this.actionInProgress = false;
    }
  }

  private showToast(_message: string): void {
  }

  private async moveTo(folder: MailFolder, message: string): Promise<void> {
    if (!this.message || this.actionInProgress) return;
    this.actionInProgress = true;
    try {
      await this.repository.moveMessages([this.message.id], folder);
      this.showToast(message);
      await this.pushCurrentAccountOperations();
      this.getUIContext().getRouter().back();
    } catch (error) {
      this.showToast(`移动失败：${error}`);
    } finally {
      this.actionInProgress = false;
    }
  }

  private replySubject(kind: string): string {
    if (!this.message) return '';
    const subject: string = this.message.subject;
    if (kind === 'forward') {
      return /^fwd?:\s/i.test(subject) ? subject : `Fwd: ${subject}`;
    }
    return /^re:\s/i.test(subject) ? subject : `Re: ${subject}`;
  }

  private uniqueReplyAllAddresses(accountEmail: string): string {
    if (!this.message) return '';
    const excluded: string[] = [accountEmail.toLowerCase(), this.message.sender.address.toLowerCase()];
    const candidates: MailAddress[] = this.message.recipients.concat(this.ccRecipients);
    const values: string[] = [];
    for (let index: number = 0; index < candidates.length; index++) {
      const address: string = candidates[index].address.trim();
      if (address.length > 0 && !excluded.includes(address.toLowerCase()) &&
        !values.map((value: string) => value.toLowerCase()).includes(address.toLowerCase())) {
        values.push(address);
      }
    }
    return values.join(', ');
  }

  private recipientDetailText(): string {
    if (!this.message) return '';
    const to: string = this.message.recipients.map((address: MailAddress) => address.address).join(', ');
    const cc: string = this.ccRecipients.map((address: MailAddress) => address.address).join(', ');
    return cc.length > 0 ? `收件人：${to}\n抄送：${cc}` : `收件人：${to.length > 0 ? to : '我'}`;
  }

  private async toggleRead(): Promise<void> {
    if (!this.message || this.actionInProgress) return;
    this.actionInProgress = true;
    try {
      await this.repository.toggleRead(this.message.id);
      this.message = await this.repository.getMessage(this.message.id);
      this.showToast(this.message?.isRead ? '已标为已读' : '已标为未读');
      await this.pushCurrentAccountOperations();
    } catch (error) {
      this.showToast(`更新已读状态失败：${error}`);
    } finally {
      this.actionInProgress = false;
    }
  }

  private async toggleStar(): Promise<void> {
    if (!this.message || this.actionInProgress) return;
    const wasStarred: boolean = this.message.isStarred;
    this.actionInProgress = true;
    try {
      await this.repository.toggleStar(this.message.id);
      this.message = await this.repository.getMessage(this.message.id);
      this.showToast(wasStarred ? '已取消星标' : '已添加星标');
      await this.pushCurrentAccountOperations();
    } catch (error) {
      this.showToast(`星标操作失败：${error}`);
    } finally {
      this.actionInProgress = false;
    }
  }

  private async pushCurrentAccountOperations(): Promise<void> {
    if (!this.message) return;
    const accounts: EmailAccount[] = await this.repository.listAccounts();
    const account: EmailAccount | undefined = accounts.find((item: EmailAccount) =>
      item.id === this.message?.accountId);
    if (!account) return;
    const result: AccountSyncResult = await this.syncService.pushPendingOperations(account);
    if (result.errorMessage.length > 0) {
      this.showToast(`本地操作已保存，将稍后同步：${result.errorMessage}`);
    }
  }

  private detailMoreMenuItems(): MenuElement[] {
    return [
      {
        value: '移到收件箱',
        icon: $r('app.media.ic_inbox'),
        action: () => this.moveTo(MailFolder.INBOX, '邮件已移到收件箱')
      },
      {
        value: '标为垃圾邮件',
        icon: $r('app.media.ic_spam'),
        action: () => this.moveTo(MailFolder.SPAM, '邮件已移到垃圾邮件')
      }
    ];
  }

  private async openComposer(kind: string): Promise<void> {
    if (!this.message) {
      return;
    }
    const accounts: EmailAccount[] = await this.repository.listAccounts();
    const currentAccount: EmailAccount | undefined = accounts.find((account: EmailAccount) =>
      account.id === this.message?.accountId);
    const cc: string = kind === 'replyAll' ? this.uniqueReplyAllAddresses(currentAccount?.email ?? '') : '';
    this.getUIContext().getRouter().pushUrl({ url: 'pages/Compose', params: {
      accountId: this.message.accountId,
      to: kind === 'forward' ? '' : this.message.sender.address,
      cc: cc,
      subject: this.replySubject(kind),
      body: kind === 'forward' ?
        `\n\n---------- 转发邮件 ----------\n发件人：${this.message.sender.address}\n主题：${this.message.subject}\n\n${this.message.plainBody}` :
        `\n\n> ${this.message.plainBody.replace(/\n/g, '\n> ')}`
    } }).catch((error: Error) => this.showToast(`无法打开写信页面：${error.message}`));
  }

  private async openAttachment(attachment: MailAttachment): Promise<void> {
    if (this.openingAttachmentId.length > 0 || this.exportingAttachmentId.length > 0) return;
    this.openingAttachmentId = attachment.id;
    try {
      const localAttachment: MailAttachment = await this.ensureLocalAttachment(attachment);
      const context: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const want: Want = {
        action: 'ohos.want.action.viewData',
        uri: localAttachment.uri,
        type: localAttachment.mimeType
      };
      await context.startAbility(want);
    } catch (error) {
      this.showToast(`无法打开附件：${error}`);
    } finally {
      this.openingAttachmentId = '';
    }
  }

  private attachmentSize(size: number): string {
    if (size <= 0) return '大小未知';
    if (size < 1024) return `${size} B`;
    if (size < 1024 * 1024) return `${(size / 1024).toFixed(1)} KB`;
    return `${(size / (1024 * 1024)).toFixed(1)} MB`;
  }

  private downloadFileName(name: string, duplicateIndex: number = 0): string {
    const sanitized: string = name.replace(/[\\/:*?"<>|\u0000-\u001F]/g, '_')
      .replace(/^\.+/, '').trim();
    const original: string = sanitized.length > 0 ? sanitized : `附件_${Date.now()}`;
    if (duplicateIndex <= 0) return original.substring(0, 180);
    const dotIndex: number = original.lastIndexOf('.');
    const hasExtension: boolean = dotIndex > 0 && dotIndex < original.length - 1;
    const extension: string = hasExtension ? original.substring(dotIndex) : '';
    const baseName: string = hasExtension ? original.substring(0, dotIndex) : original;
    const suffix: string = ` (${duplicateIndex})`;
    const maximumBaseLength: number = Math.max(1, 180 - suffix.length - extension.length);
    return `${baseName.substring(0, maximumBaseLength)}${suffix}${extension}`;
  }

  private cacheFilePath(uri: string): string {
    if (!uri.startsWith('file://')) return uri;
    const path: string = uri.substring('file://'.length);
    try {
      return decodeURIComponent(path);
    } catch (_error) {
      return path;
    }
  }

  private async copyAttachmentToUri(sourceUri: string, destinationUri: string): Promise<void> {
    let source: fileIo.File | undefined = undefined;
    let destination: fileIo.File | undefined = undefined;
    try {
      source = await fileIo.open(this.cacheFilePath(sourceUri), fileIo.OpenMode.READ_ONLY);
      destination = await fileIo.open(destinationUri, fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.TRUNC);
      const buffer: ArrayBuffer = new ArrayBuffer(64 * 1024);
      let readLength: number = await fileIo.read(source.fd, buffer);
      while (readLength > 0) {
        const chunk: ArrayBuffer = readLength === buffer.byteLength ? buffer : buffer.slice(0, readLength);
        await fileIo.write(destination.fd, chunk);
        readLength = await fileIo.read(source.fd, buffer);
      }
    } catch (error) {
      throw new Error(`复制附件失败：${describeError(error)}`);
    } finally {
      try {
        if (source) await fileIo.close(source);
      } catch (_closeError) {
      }
      try {
        if (destination) await fileIo.close(destination);
      } catch (_closeError) {
      }
    }
  }

  private async ensureLocalAttachment(attachment: MailAttachment): Promise<MailAttachment> {
    if (attachment.uri.length > 0) return attachment;
    if (!this.message) throw new Error('邮件尚未加载完成');
    const localAttachment: MailAttachment = await this.syncService.fetchAttachment(this.message, attachment);
    this.attachments = this.attachments.map((item: MailAttachment) =>
      item.id === localAttachment.id ? localAttachment : item);
    return localAttachment;
  }

  private async exportAttachment(attachment: MailAttachment): Promise<void> {
    if (this.openingAttachmentId.length > 0 || this.exportingAttachmentId.length > 0) return;
    this.exportingAttachmentId = attachment.id;
    try {
      const localAttachment: MailAttachment = await this.ensureLocalAttachment(attachment);
      const context: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const options: picker.DocumentSaveOptions = new picker.DocumentSaveOptions();
      const fileName: string = this.downloadFileName(localAttachment.name);
      options.newFileNames = [fileName];
      const uris: string[] = await new picker.DocumentViewPicker(context).save(options);
      if (uris.length === 0) return;
      await this.copyAttachmentToUri(localAttachment.uri, uris[0]);
      this.showToast(`已导出 ${fileName}`);
    } catch (error) {
      const description: string = describeError(error);
      if (!description.toLowerCase().includes('cancel') && !description.includes('取消')) {
        this.showToast(`附件导出失败：${description}`);
      }
    } finally {
      this.exportingAttachmentId = '';
    }
  }

  @Builder
  private tableBlock(block: MailContentBlock) {
    Scroll() {
      Column() {
        ForEach(block.rows, (row: string[], rowIndex: number) => {
          Row() {
            ForEach(row, (cell: string) => {
              Text(this.displayText(cell).length > 0 ? this.displayText(cell) : ' ')
                .width(this.tableCellWidth(block)).fontSize(14).lineHeight(21)
                .fontWeight(rowIndex === 0 ? FontWeight.Medium : FontWeight.Regular)
                .fontColor(ThunderbirdTheme.onSurface)
                .padding({ left: 9, right: 9, top: 8, bottom: 8 })
                .backgroundColor(rowIndex === 0 ? ThunderbirdTheme.surfaceLow : Color.Transparent)
                .border({ width: 0.5, color: ThunderbirdTheme.outlineVariant })
            })
          }.width(this.tableWidth(block)).alignItems(VerticalAlign.Top)
        })
      }.width(this.tableWidth(block))
    }
    .width('100%').scrollable(ScrollDirection.Horizontal).scrollBar(BarState.Auto).margin({ bottom: 16 })
    .border({ width: 0.5, color: ThunderbirdTheme.outlineVariant }).borderRadius(4)
  }

  @Builder
  private contentBlock(block: MailContentBlock) {
    if (block.type === MailContentBlockType.PARAGRAPH) {
      Text(this.displayText(block.text))
        .width('100%').fontSize(17).lineHeight(28).fontColor(ThunderbirdTheme.onSurface)
        .margin({ bottom: 14 })
    } else if (block.type === MailContentBlockType.HEADING) {
      Text(this.displayText(block.text))
        .width('100%').fontSize(this.headingSize(block.level)).lineHeight(this.headingSize(block.level) + 8)
        .fontWeight(FontWeight.Bold).fontColor(ThunderbirdTheme.onSurface)
        .margin({ top: 4, bottom: 12 })
    } else if (block.type === MailContentBlockType.QUOTE) {
      Row() {
        Text(this.displayText(block.text))
          .layoutWeight(1).fontSize(15).lineHeight(24).fontColor(ThunderbirdTheme.onSurfaceVariant)
      }
      .width('100%').padding({ left: 12, right: 10, top: 10, bottom: 10 })
      .backgroundColor(ThunderbirdTheme.surfaceLow)
      .border({ width: { left: 3 }, color: ThunderbirdTheme.outlineVariant })
      .borderRadius(4).margin({ left: Math.min(block.level, 3) * 6, bottom: 14 })
    } else if (block.type === MailContentBlockType.LIST_ITEM) {
      Row({ space: 8 }) {
        Text(block.ordered ? `${block.position}.` : '•')
          .width(24).fontSize(16).lineHeight(27).fontColor(ThunderbirdTheme.onSurfaceVariant)
          .textAlign(TextAlign.End)
        Text(this.displayText(block.text))
          .layoutWeight(1).fontSize(17).lineHeight(27).fontColor(ThunderbirdTheme.onSurface)
      }
      .width('100%').padding({ left: Math.min(block.level, 4) * 8 }).margin({ bottom: 7 })
    } else if (block.type === MailContentBlockType.IMAGE) {
      if (/^cid:/i.test(block.url)) {
        Text(this.displayText(block.text).length > 0 ? `内嵌图片：${this.displayText(block.text)}` :
          '内嵌图片暂时无法显示')
          .width('100%').fontSize(13).fontColor(ThunderbirdTheme.onSurfaceVariant).padding(12)
          .backgroundColor(ThunderbirdTheme.surfaceLow).borderRadius(6).margin({ bottom: 16 })
      } else if (this.remoteImages || !/^https?:\/\//i.test(block.url)) {
        Column({ space: 6 }) {
          Image(block.url).width('100%').constraintSize({ maxHeight: 420 })
            .objectFit(ImageFit.Contain).borderRadius(4)
          if (this.displayText(block.text).length > 0) {
            Text(this.displayText(block.text)).width('100%').fontSize(12).lineHeight(18)
              .fontColor(ThunderbirdTheme.onSurfaceVariant).textAlign(TextAlign.Center)
          }
        }.width('100%').margin({ bottom: 16 })
      }
    } else if (block.type === MailContentBlockType.DIVIDER) {
      Divider().width('100%').color(ThunderbirdTheme.outlineVariant).margin({ top: 5, bottom: 18 })
    } else if (block.type === MailContentBlockType.CODE) {
      Text(this.displayText(block.text))
        .width('100%').fontSize(14).lineHeight(22).fontFamily('monospace')
        .fontColor(ThunderbirdTheme.onSurface).padding(12)
        .backgroundColor(ThunderbirdTheme.surfaceLow).borderRadius(6).margin({ bottom: 16 })
    } else if (block.type === MailContentBlockType.TABLE) {
      this.tableBlock(block)
    }
  }

  @Builder
  private quotedHistoryBlock(block: MailContentBlock) {
    if (this.isReplyHeader(block.text)) {
      Text(this.cleanQuotedText(block.text))
        .width('100%').fontSize(13).lineHeight(20).fontWeight(FontWeight.Medium)
        .fontColor(ThunderbirdTheme.onSurfaceVariant).margin({ bottom: 10 })
    } else if (block.type === MailContentBlockType.QUOTE || block.type === MailContentBlockType.PARAGRAPH) {
      Text(this.cleanQuotedText(block.text))
        .width('100%').fontSize(15).lineHeight(24).fontColor(ThunderbirdTheme.onSurfaceVariant)
        .margin({ bottom: 10 })
    } else {
      this.contentBlock(block)
    }
  }

  @Builder
  private quotedHistory() {
    Column() {
      Row({ space: 8 }) {
        Image($r('app.media.ic_more_horizontal')).width(20).height(20).objectFit(ImageFit.Contain)
          .fillColor(ThunderbirdTheme.onSurfaceVariant)
        Text(this.showQuotedHistory ? '收起引用邮件' : '显示引用邮件')
          .layoutWeight(1).fontSize(14).fontWeight(FontWeight.Medium)
          .fontColor(ThunderbirdTheme.onSurfaceVariant)
        Image(this.showQuotedHistory ? $r('app.media.ic_chevron_up') : $r('app.media.ic_chevron_down'))
          .width(18).height(18).objectFit(ImageFit.Contain).fillColor(ThunderbirdTheme.onSurfaceVariant)
      }
      .width('100%').height(44).padding({ left: 12, right: 12 })
      .backgroundColor(ThunderbirdTheme.surfaceLow).borderRadius(8)
      .onClick(() => this.showQuotedHistory = !this.showQuotedHistory)

      if (this.showQuotedHistory) {
        Column() {
          ForEach(this.quotedHistoryBlocks(), (block: MailContentBlock) => {
            this.quotedHistoryBlock(block)
          })
        }
        .width('100%').padding({ left: 14, right: 12, top: 14, bottom: 4 })
        .backgroundColor(ThunderbirdTheme.surfaceLow)
        .border({ width: { left: 3 }, color: ThunderbirdTheme.outlineVariant })
        .borderRadius(6).margin({ top: 8 })
        .alignItems(HorizontalAlign.Start)
      }
    }.width('100%').margin({ bottom: 20 })
  }

  @Builder
  private toolbarButton(icon: Resource, action: () => void) {
    Button() {
      Image(icon).width(23).height(23).objectFit(ImageFit.Contain)
    }
    .width(44).height(44).backgroundColor(Color.Transparent).borderRadius(22).onClick(action)
  }

  @Builder
  private attachment(attachment: MailAttachment) {
    Row({ space: 12 }) {
      Stack() {
        Rect().width(42).height(42).radius(10).fill(ThunderbirdTheme.primaryContainer)
        if (this.openingAttachmentId === attachment.id) {
          LoadingProgress().width(21).height(21).color(ThunderbirdTheme.primary)
        } else {
          Image(attachment.mimeType.startsWith('image/') ? $r('app.media.ic_image') :
            $r('app.media.ic_attachment')).width(22).height(22).objectFit(ImageFit.Contain)
            .fillColor(ThunderbirdTheme.primary)
        }
      }
      Column({ space: 3 }) {
        Text(attachment.name).fontSize(14).fontWeight(FontWeight.Medium).fontColor(ThunderbirdTheme.onSurface)
          .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
        Text(this.attachmentSize(attachment.size))
          .fontSize(12).fontColor(ThunderbirdTheme.onSurfaceVariant)
      }
      .layoutWeight(1).alignItems(HorizontalAlign.Start)
      .onClick(() => this.openAttachment(attachment))
      Button() {
        if (this.exportingAttachmentId === attachment.id) {
          LoadingProgress().width(20).height(20).color(ThunderbirdTheme.primary)
        } else {
          Image($r('app.media.ic_export')).width(21).height(21).objectFit(ImageFit.Contain)
            .fillColor(ThunderbirdTheme.primary)
        }
      }
      .width(44).height(44).backgroundColor(Color.Transparent).borderRadius(22)
      .accessibilityText('导出或另存为')
      .enabled(this.openingAttachmentId.length === 0 && this.exportingAttachmentId.length === 0)
      .onClick(() => this.exportAttachment(attachment))
    }
    .width('100%').height(66).padding({ left: 12, right: 8 })
    .border({ width: 1, color: ThunderbirdTheme.cardBorder }).borderRadius(ThunderbirdTheme.cardRadius)
    .backgroundColor(ThunderbirdTheme.surfaceLow)
  }

  @Builder
  private replyAction(icon: Resource, label: string, kind: string) {
    Button() {
      Row({ space: 8 }) {
        Image(icon).width(21).height(21).objectFit(ImageFit.Contain)
          .fillColor(kind === 'reply' ? ThunderbirdTheme.onPrimary : ThunderbirdTheme.primary)
        Text(label).fontSize(14).fontWeight(FontWeight.Medium)
          .fontColor(kind === 'reply' ? ThunderbirdTheme.onPrimary : ThunderbirdTheme.primary)
      }
    }
    .layoutWeight(1).height(46)
    .backgroundColor(kind === 'reply' ? ThunderbirdTheme.primary : ThunderbirdTheme.surfaceLowest)
    .border({ width: 1, color: kind === 'reply' ? ThunderbirdTheme.primary : ThunderbirdTheme.outlineVariant })
    .borderRadius(ThunderbirdTheme.controlRadius)
    .enabled(!this.loadingBody && this.bodyLoadError.length === 0)
    .onClick(() => this.openComposer(kind))
  }

  build() {
    Column() {
      Row() {
        this.toolbarButton($r('app.media.ic_back'), () => this.getUIContext().getRouter().back())
        Blank()
        this.toolbarButton($r('app.media.ic_archive'), () => this.archive())
        this.toolbarButton($r('app.media.ic_delete'), () => this.remove())
        this.toolbarButton($r('app.media.ic_mail'), () => this.toggleRead())
        Button() {
          Image($r('app.media.ic_more')).width(23).height(23).objectFit(ImageFit.Contain)
        }
        .width(44).height(44).backgroundColor(Color.Transparent).borderRadius(22)
        .bindMenu(this.detailMoreMenuItems(), { placement: Placement.BottomRight, enableArrow: true })
      }
      .width('100%').height(56).padding({ left: 4, right: 4 })
      .backgroundColor(ThunderbirdTheme.surface)

      if (this.message) {
        Column() {
          Row({ space: 10 }) {
            Text(this.message.subject)
              .layoutWeight(1).fontSize(20).lineHeight(27).fontWeight(FontWeight.Bold)
              .fontColor(ThunderbirdTheme.onSurface)
            Button() {
              Image(this.message.isStarred ? $r('app.media.ic_star_filled') : $r('app.media.ic_star'))
                .width(25).height(25).objectFit(ImageFit.Contain)
            }
            .width(44).height(44).backgroundColor(Color.Transparent).borderRadius(22)
            .enabled(!this.actionInProgress).onClick(() => this.toggleStar())
          }
          .width('100%').alignItems(VerticalAlign.Top).margin({ bottom: 18 })

          Row({ space: 12 }) {
            Stack() {
              Circle().width(44).height(44).fill(ThunderbirdTheme.primary)
              Text(this.message.sender.name.substring(0, 1).toUpperCase())
                .fontSize(17).fontWeight(FontWeight.Bold).fontColor(ThunderbirdTheme.onPrimary)
            }
            Column({ space: 4 }) {
              Row() {
                Text(this.message.sender.name).layoutWeight(1).fontSize(15)
                  .fontWeight(FontWeight.Bold).fontColor(ThunderbirdTheme.onSurface).maxLines(1)
                Text(this.message.receivedAt).fontSize(12).fontColor(ThunderbirdTheme.onSurfaceVariant)
                  .constraintSize({ maxWidth: 120 }).maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis }).textAlign(TextAlign.End)
              }.width('100%')
              Text(this.message.sender.address).fontSize(12).fontColor(ThunderbirdTheme.onSurfaceVariant).maxLines(1)
              Row({ space: 4 }) {
                Text(this.showRecipientDetails ? this.recipientDetailText() : '收件人：我')
                  .fontSize(12).fontColor(ThunderbirdTheme.onSurfaceVariant)
                  .maxLines(this.showRecipientDetails ? 3 : 1)
                Image(this.showRecipientDetails ? $r('app.media.ic_chevron_up') :
                  $r('app.media.ic_chevron_down'))
                  .width(15).height(15).objectFit(ImageFit.Contain)
              }.onClick(() => this.showRecipientDetails = !this.showRecipientDetails)
            }.layoutWeight(1).alignItems(HorizontalAlign.Start)
          }
          .width('100%').padding({ bottom: 18 })

          Divider().color(ThunderbirdTheme.outlineVariant)
        }
        .width('100%').padding({ left: 16, right: 16, top: 16 })
        .backgroundColor(ThunderbirdTheme.surfaceLowest)

        Scroll() {
          Column() {
            if (this.loadingBody) {
              Row({ space: 10 }) {
                LoadingProgress().width(24).height(24).color(ThunderbirdTheme.primary)
                Text('正在加载正文…').fontSize(13).fontColor(ThunderbirdTheme.onSurfaceVariant)
              }.width('100%').padding({ top: 10, bottom: 18 })
            } else if (this.bodyLoadError.length > 0) {
              Column({ space: 12 }) {
                Text(this.bodyLoadError).fontSize(13).lineHeight(20).fontColor(ThunderbirdTheme.onSurfaceVariant)
                Button('重新加载').height(40).backgroundColor(ThunderbirdTheme.primary)
                  .fontColor(ThunderbirdTheme.onPrimary)
                  .onClick(() => {
                    if (this.message) this.loadMessage(this.message.id);
                  })
              }.width('100%').alignItems(HorizontalAlign.Start).margin({ bottom: 18 })
            }
            if (!this.remoteImages && this.hasRemoteContentImages()) {
              Row({ space: 8 }) {
                Image($r('app.media.ic_image')).width(18).height(18).objectFit(ImageFit.Contain)
                  .fillColor(ThunderbirdTheme.onSurfaceVariant)
                Text('已阻止远程图片').layoutWeight(1).fontSize(12)
                  .fontColor(ThunderbirdTheme.onSurfaceVariant)
                Text('显示图片').fontSize(12).fontWeight(FontWeight.Medium).fontColor(ThunderbirdTheme.primary)
              }
              .width('100%').height(44).padding({ left: 10, right: 10 })
              .backgroundColor(ThunderbirdTheme.surfaceContainer).borderRadius(8)
              .margin({ bottom: 14 }).onClick(() => this.remoteImages = true)
            }

            ForEach(this.primaryContentBlocks(), (block: MailContentBlock) => {
              this.contentBlock(block)
            })

            if (this.quotedHistoryBlocks().length > 0) {
              this.quotedHistory()
            }

            if (this.contentBlocks().length > 0) {
              Blank().height(10)
            }

            if (this.attachments.length > 0) {
              Text(`附件 (${this.attachments.length})`).width('100%').fontSize(15).fontWeight(FontWeight.Bold)
                .fontColor(ThunderbirdTheme.onSurface).margin({ bottom: 12 })
              Column({ space: 10 }) {
                ForEach(this.attachments, (attachment: MailAttachment) => {
                  this.attachment(attachment)
                }, (attachment: MailAttachment) => attachment.id)
              }.width('100%').margin({ bottom: 26 })
            }

          }
          .width('100%')
          .padding({ left: 16, right: 16, top: 18, bottom: 20 })
          .alignItems(HorizontalAlign.Start)
          .justifyContent(FlexAlign.Start)
        }
        .layoutWeight(1).width('100%').scrollBar(BarState.Off).align(Alignment.TopStart)
        .backgroundColor(ThunderbirdTheme.surfaceLowest)

        Row({ space: 10 }) {
          this.replyAction($r('app.media.ic_reply'), '回复', 'reply')
          this.replyAction($r('app.media.ic_forward'), '转发', 'forward')
        }
        .width('100%').height(70).padding({ left: 16, right: 16, top: 10, bottom: 14 })
        .backgroundColor(ThunderbirdTheme.surfaceLowest)
        .border({ width: { top: 1 }, color: ThunderbirdTheme.outlineVariant })
      } else {
        Column({ space: 12 }) {
          LoadingProgress().width(36).height(36).color(ThunderbirdTheme.primary)
          Text('正在加载邮件').fontSize(13).fontColor(ThunderbirdTheme.onSurfaceVariant)
        }.layoutWeight(1).width('100%').justifyContent(FlexAlign.Center)
      }
    }
    .width('100%').height('100%').backgroundColor(ThunderbirdTheme.surfaceLowest)
  }
}
