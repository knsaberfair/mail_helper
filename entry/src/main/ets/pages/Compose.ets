import { picker } from '@kit.CoreFileKit';
import { photoAccessHelper } from '@kit.MediaLibraryKit';
import { LocalMailRepository } from '../data/LocalMailRepository';
import { DraftMessage, EmailAccount, MailAttachment } from '../model/MailModels';
import { ThunderbirdTheme } from '../theme/ThunderbirdTheme';
import { MailSendService } from '../service/MailSendService';

interface ComposeParams {
  draftId?: string;
  accountId?: string;
  to?: string;
  cc?: string;
  bcc?: string;
  subject?: string;
  body?: string;
}

@Entry
@Component
struct Compose {
  private repository: LocalMailRepository = LocalMailRepository.shared();
  private sendService: MailSendService = new MailSendService(this.repository);
  @State private accounts: EmailAccount[] = [];
  @State private selectedAccountId: string = '';
  @State private to: string = '';
  @State private cc: string = '';
  @State private bcc: string = '';
  @State private subject: string = '';
  @State private body: string = '';
  @State private showCcBcc: boolean = false;
  @State private isSending: boolean = false;
  @State private attachments: MailAttachment[] = [];
  @State private requestReadReceipt: boolean = false;
  @State private showFormatToolbar: boolean = false;
  @State private autoSaveText: string = '草稿自动保存';
  @State private recentRecipients: string[] = [];
  @State private activeRecipientField: string = '';
  @State private toInput: string = '';
  @State private ccInput: string = '';
  @State private bccInput: string = '';
  @State private invalidRecipientField: string = '';
  private draftId: string = '';
  private autoSaveTimer: number = -1;

  aboutToAppear(): void {
    const params: ComposeParams = this.getUIContext().getRouter().getParams() as ComposeParams;
    this.draftId = params.draftId ?? '';
    this.to = params.to ?? '';
    this.cc = params.cc ?? '';
    this.bcc = params.bcc ?? '';
    this.subject = params.subject ?? '';
    this.body = params.body ?? '';
    this.showCcBcc = this.cc.length > 0 || this.bcc.length > 0;
    this.loadComposer(params.accountId ?? '');
  }

  private async loadComposer(preferredAccountId: string): Promise<void> {
    const accounts: EmailAccount[] = await this.repository.listAccounts();
    const recentRecipients: string[] = await this.repository.listRecentRecipients();
    this.accounts = accounts;
    this.recentRecipients = recentRecipients;
    if (this.draftId.length > 0) {
      const draft: DraftMessage | undefined = await this.repository.getDraft(this.draftId);
      if (draft) {
        this.selectedAccountId = draft.accountId;
        this.to = draft.to;
        this.cc = draft.cc;
        this.bcc = draft.bcc;
        this.subject = draft.subject;
        this.body = draft.body;
        this.attachments = draft.attachments;
        this.requestReadReceipt = draft.requestReadReceipt;
        this.showCcBcc = draft.cc.length > 0 || draft.bcc.length > 0;
        return;
      }
    }
    if (preferredAccountId.length > 0) {
      this.selectedAccountId = preferredAccountId;
    } else if (this.accounts.length > 0) {
      this.selectedAccountId = this.accounts[0].id;
    }
  }

  private currentAccount(): EmailAccount | undefined {
    return this.accounts.find((account: EmailAccount) => account.id === this.selectedAccountId);
  }

  private accountMenuItems(): MenuElement[] {
    return this.accounts.map((account: EmailAccount): MenuElement => {
      return {
        value: account.id === this.selectedAccountId ?
          `已选 · ${account.displayName} · ${account.email}` : `${account.displayName} · ${account.email}`,
        icon: $r('app.media.ic_mail'),
        action: () => {
          this.selectedAccountId = account.id;
          this.scheduleAutoSave();
        }
      };
    });
  }

  private composeMoreMenuItems(): MenuElement[] {
    return [
      {
        value: '立即保存草稿',
        icon: $r('app.media.ic_draft'),
        action: () => this.saveCurrentDraft(true)
      },
      {
        value: this.requestReadReceipt ? '取消阅读回执' : '请求阅读回执',
        icon: $r('app.media.ic_mail'),
        action: () => {
          this.requestReadReceipt = !this.requestReadReceipt;
          this.scheduleAutoSave();
        }
      },
      {
        value: '舍弃草稿',
        icon: $r('app.media.ic_delete'),
        action: () => this.discardDraft()
      }
    ];
  }

  private buildDraft(): DraftMessage {
    return new DraftMessage(this.selectedAccountId, this.to, this.cc, this.subject, this.body,
      this.bcc, this.draftId, this.attachments, this.requestReadReceipt);
  }

  private hasDraftContent(): boolean {
    return this.to.length > 0 || this.cc.length > 0 || this.bcc.length > 0 ||
      this.subject.length > 0 || this.body.length > 0 || this.attachments.length > 0;
  }

  private scheduleAutoSave(): void {
    if (this.autoSaveTimer >= 0) {
      clearTimeout(this.autoSaveTimer);
    }
    this.autoSaveText = '等待自动保存';
    this.autoSaveTimer = setTimeout(() => {
      this.saveCurrentDraft(false);
    }, 1200);
  }

  private async saveCurrentDraft(showFeedback: boolean): Promise<void> {
    if (showFeedback && !this.commitAllRecipientInputs()) {
      this.autoSaveText = '请检查邮箱地址';
      return;
    }
    if (!this.hasDraftContent() || this.selectedAccountId.length === 0) {
      this.autoSaveText = '草稿自动保存';
      return;
    }
    try {
      this.autoSaveText = '正在保存草稿';
      this.draftId = await this.repository.saveDraft(this.buildDraft());
      await this.rememberCurrentRecipients();
      this.autoSaveText = '草稿已保存';
      if (showFeedback) {
        this.showToast('草稿已保存');
      }
    } catch (error) {
      this.autoSaveText = '草稿保存失败';
      if (showFeedback) {
        this.showToast(`${error}`);
      }
    }
  }

  private async discardDraft(): Promise<void> {
    if (this.autoSaveTimer >= 0) {
      clearTimeout(this.autoSaveTimer);
    }
    if (this.draftId.length > 0) {
      await this.repository.deleteDraft(this.draftId);
    }
    this.showToast('草稿已舍弃');
    this.getUIContext().getRouter().back();
  }

  private attachmentName(uri: string): string {
    const cleanUri: string = uri.split('?')[0];
    const parts: string[] = cleanUri.split('/');
    const name: string = parts.length > 0 ? parts[parts.length - 1] : '';
    return name.length > 0 ? name : '附件';
  }

  private addAttachmentUris(uris: string[], mimeType: string): void {
    const existingUris: string[] = this.attachments.map((attachment: MailAttachment) => attachment.uri);
    const additions: MailAttachment[] = [];
    for (let index: number = 0; index < uris.length; index++) {
      if (!existingUris.includes(uris[index])) {
        additions.push(new MailAttachment(`attachment_${Date.now()}_${index}`, uris[index],
          this.attachmentName(uris[index]), mimeType));
      }
    }
    if (additions.length > 0) {
      this.attachments = this.attachments.concat(additions);
      this.scheduleAutoSave();
    }
  }

  private async selectAttachments(): Promise<void> {
    try {
      const documentPicker: picker.DocumentViewPicker = new picker.DocumentViewPicker();
      const options: picker.DocumentSelectOptions = new picker.DocumentSelectOptions();
      options.maxSelectNumber = 10;
      const uris: string[] = await documentPicker.select(options);
      this.addAttachmentUris(uris, 'application/octet-stream');
    } catch (error) {
      this.showToast(`未能选择附件：${error}`);
    }
  }

  private async selectImages(): Promise<void> {
    try {
      const photoPicker: photoAccessHelper.PhotoViewPicker = new photoAccessHelper.PhotoViewPicker();
      const options: photoAccessHelper.PhotoSelectOptions = new photoAccessHelper.PhotoSelectOptions();
      options.MIMEType = photoAccessHelper.PhotoViewMIMETypes.IMAGE_TYPE;
      options.maxSelectNumber = 10;
      const result: photoAccessHelper.PhotoSelectResult = await photoPicker.select(options);
      this.addAttachmentUris(result.photoUris, 'image/*');
    } catch (error) {
      this.showToast(`未能选择图片：${error}`);
    }
  }

  private removeAttachment(attachmentId: string): void {
    this.attachments = this.attachments.filter((attachment: MailAttachment) => attachment.id !== attachmentId);
    this.scheduleAutoSave();
  }

  private insertFormatting(prefix: string, suffix: string): void {
    this.body = `${this.body}${this.body.length > 0 ? '\n' : ''}${prefix}文本${suffix}`;
    this.scheduleAutoSave();
  }

  private async send(): Promise<void> {
    if (!this.commitAllRecipientInputs()) {
      this.autoSaveText = '请检查邮箱地址';
      return;
    }
    if (this.selectedAccountId.length === 0) {
      this.showToast('请先添加或选择发件账户');
      return;
    }
    if (this.to.trim().length === 0) {
      this.showToast('请输入收件人');
      return;
    }
    const invalidAddress: string = this.firstInvalidAddress();
    if (invalidAddress.length > 0) {
      this.showToast(`邮箱地址格式不正确：${invalidAddress}`);
      return;
    }
    if (this.subject.trim().length === 0) {
      this.getUIContext().showAlertDialog({
        title: '邮件没有主题',
        message: '确定仍要发送这封邮件吗？',
        primaryButton: { value: '返回填写', action: () => {} },
        secondaryButton: { value: '继续发送', action: () => this.deliver() }
      });
      return;
    }
    await this.deliver();
  }

  private mailbox(value: string): string {
    const clean: string = value.trim();
    const angle: RegExpMatchArray | null = clean.match(/<([^<>]+)>/);
    return (angle ? angle[1] : clean).trim();
  }

  private addressValues(value: string): string[] {
    return value.split(/[;,，；\r\n]+/).map((item: string) => item.trim())
      .filter((item: string) => item.length > 0);
  }

  private isValidAddress(value: string): boolean {
    return /^[^\s@<>]+@[^\s@<>]+\.[^\s@<>]+$/.test(this.mailbox(value));
  }

  private recipientValue(field: string): string {
    if (field === 'to') return this.to;
    if (field === 'cc') return this.cc;
    return this.bcc;
  }

  private recipientInput(field: string): string {
    if (field === 'to') return this.toInput;
    if (field === 'cc') return this.ccInput;
    return this.bccInput;
  }

  private setRecipientInput(field: string, value: string): void {
    if (field === 'to') {
      this.toInput = value;
    } else if (field === 'cc') {
      this.ccInput = value;
    } else {
      this.bccInput = value;
    }
  }

  private setRecipientValue(field: string, value: string): void {
    if (field === 'to') {
      this.to = value;
    } else if (field === 'cc') {
      this.cc = value;
    } else {
      this.bcc = value;
    }
  }

  private recipientAddresses(field: string): string[] {
    return this.addressValues(this.recipientValue(field));
  }

  private addRecipients(field: string, values: string[]): boolean {
    const current: string[] = this.recipientAddresses(field);
    const allSelected: string[] = this.selectedRecipientAddresses();
    let added: boolean = false;
    for (let index: number = 0; index < values.length; index++) {
      const address: string = this.mailbox(values[index]);
      if (!this.isValidAddress(address)) continue;
      const lowerAddress: string = address.toLowerCase();
      if (!allSelected.includes(lowerAddress)) {
        current.push(address);
        allSelected.push(lowerAddress);
        added = true;
      }
    }
    if (added) {
      this.setRecipientValue(field, current.join(', '));
      this.scheduleAutoSave();
    }
    return added;
  }

  private removeRecipient(field: string, address: string): void {
    const remaining: string[] = this.recipientAddresses(field)
      .filter((item: string) => item.toLowerCase() !== address.toLowerCase());
    this.setRecipientValue(field, remaining.join(', '));
    this.scheduleAutoSave();
  }

  private handleRecipientInput(field: string, value: string): void {
    this.invalidRecipientField = '';
    if (!/[;,，；\s]/.test(value)) {
      this.setRecipientInput(field, value);
      return;
    }
    const parts: string[] = value.split(/[;,，；\s]+/).filter((item: string) => item.length > 0);
    const remaining: string[] = [];
    for (let index: number = 0; index < parts.length; index++) {
      if (this.isValidAddress(parts[index])) {
        this.addRecipients(field, [parts[index]]);
      } else {
        remaining.push(parts[index]);
      }
    }
    this.setRecipientInput(field, remaining.join(' '));
  }

  private commitRecipientInput(field: string): boolean {
    const value: string = this.recipientInput(field).trim();
    if (value.length === 0) {
      if (this.invalidRecipientField === field) this.invalidRecipientField = '';
      return true;
    }
    const parts: string[] = value.split(/[;,，；\s]+/).filter((item: string) => item.length > 0);
    for (let index: number = 0; index < parts.length; index++) {
      if (!this.isValidAddress(parts[index])) {
        this.invalidRecipientField = field;
        return false;
      }
    }
    this.addRecipients(field, parts);
    this.setRecipientInput(field, '');
    if (this.invalidRecipientField === field) this.invalidRecipientField = '';
    return true;
  }

  private commitAllRecipientInputs(): boolean {
    if (!this.commitRecipientInput('to')) return false;
    if (!this.commitRecipientInput('cc')) return false;
    return this.commitRecipientInput('bcc');
  }

  private validCurrentRecipients(): string[] {
    const pattern: RegExp = /^[^\s@<>]+@[^\s@<>]+\.[^\s@<>]+$/;
    const values: string[] = this.addressValues(`${this.to},${this.cc},${this.bcc}`);
    const addresses: string[] = [];
    for (let index: number = 0; index < values.length; index++) {
      const address: string = this.mailbox(values[index]);
      if (pattern.test(address) && !addresses.some((item: string) =>
        item.toLowerCase() === address.toLowerCase())) {
        addresses.push(address);
      }
    }
    return addresses;
  }

  private async rememberCurrentRecipients(): Promise<void> {
    const addresses: string[] = this.validCurrentRecipients();
    if (addresses.length > 0) {
      this.recentRecipients = await this.repository.rememberRecentRecipients(addresses);
    }
  }

  private selectedRecipientAddresses(): string[] {
    return this.validCurrentRecipients().map((address: string) => address.toLowerCase());
  }

  private availableRecentRecipients(): string[] {
    const selected: string[] = this.selectedRecipientAddresses();
    const query: string = this.recipientInput(this.activeRecipientField).trim().toLowerCase();
    return this.recentRecipients.filter((address: string) => !selected.includes(address.toLowerCase()) &&
      (query.length === 0 || address.toLowerCase().includes(query))).slice(0, 10);
  }

  private selectRecentRecipient(address: string): void {
    if (this.activeRecipientField.length === 0) return;
    this.addRecipients(this.activeRecipientField, [address]);
    this.setRecipientInput(this.activeRecipientField, '');
  }

  private firstInvalidAddress(): string {
    const values: string[] = this.addressValues(`${this.to},${this.cc},${this.bcc}`);
    const pattern: RegExp = /^[^\s@<>]+@[^\s@<>]+\.[^\s@<>]+$/;
    for (let index: number = 0; index < values.length; index++) {
      if (!pattern.test(this.mailbox(values[index]))) {
        return values[index];
      }
    }
    return '';
  }

  private async deliver(): Promise<void> {
    if (this.isSending) return;
    this.isSending = true;
    try {
      if (this.autoSaveTimer >= 0) {
        clearTimeout(this.autoSaveTimer);
      }
      await this.sendService.send(this.buildDraft());
      this.showToast('邮件已发送');
      this.getUIContext().getRouter().back();
    } catch (error) {
      await this.saveCurrentDraft(false);
      this.showToast(`发送失败，草稿已保留：${error}`);
    } finally {
      this.isSending = false;
    }
  }

  private async close(): Promise<void> {
    if (this.autoSaveTimer >= 0) {
      clearTimeout(this.autoSaveTimer);
    }
    if (!this.commitAllRecipientInputs()) {
      this.autoSaveText = '请检查邮箱地址';
      return;
    }
    if (this.hasDraftContent()) {
      await this.saveCurrentDraft(true);
    }
    this.getUIContext().getRouter().back();
  }

  private showToast(_message: string): void {
  }

  @Builder
  private fieldLabel(label: string) {
    Text(label).width(58).fontSize(13).fontColor(ThunderbirdTheme.onSurfaceVariant)
  }

  @Builder
  private recipientEditor(field: string, placeholder: string, fontSize: number) {
    Column({ space: 2 }) {
      if (this.recipientAddresses(field).length > 0) {
        Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.Start, alignItems: ItemAlign.Start }) {
          ForEach(this.recipientAddresses(field), (address: string) => {
            Button() {
              Row({ space: 4 }) {
                Text(address).fontSize(12).fontColor(ThunderbirdTheme.onPrimaryContainer)
                  .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
                  .constraintSize({ maxWidth: 188 })
                Image($r('app.media.ic_close')).width(13).height(13).objectFit(ImageFit.Contain)
                  .fillColor(ThunderbirdTheme.onPrimaryContainer)
              }
            }
            .height(32).padding({ left: 10, right: 8 })
            .margin({ right: 6, bottom: 6 })
            .backgroundColor(ThunderbirdTheme.primaryContainer)
            .borderRadius(ThunderbirdTheme.pillRadius)
            .onClick(() => this.removeRecipient(field, address))
          }, (address: string) => `${field}_${address}`)
        }
        .width('100%')
      }
      TextInput({ placeholder: placeholder, text: this.recipientInput(field) })
        .width('100%').height(44).fontSize(fontSize).type(InputType.Email)
        .padding({ left: 4, right: 4 })
        .backgroundColor(this.invalidRecipientField === field ? ThunderbirdTheme.errorContainer : Color.Transparent)
        .borderRadius(ThunderbirdTheme.controlRadius)
        .onChange((value: string) => this.handleRecipientInput(field, value))
        .onFocus(() => this.activeRecipientField = field)
        .onBlur(() => this.commitRecipientInput(field))
        .onSubmit(() => this.commitRecipientInput(field))
    }
    .layoutWeight(1).alignItems(HorizontalAlign.Start)
  }

  @Builder
  private bottomTool(icon: Resource, action: () => void) {
    Button() {
      Image(icon).width(22).height(22).objectFit(ImageFit.Contain)
        .fillColor(ThunderbirdTheme.onSurfaceVariant)
    }
    .width(48).height(48).backgroundColor(Color.Transparent).onClick(action)
  }

  @Builder
  private recentRecipientPicker(field: string) {
    if (this.activeRecipientField === field && this.availableRecentRecipients().length > 0) {
      Row({ space: 8 }) {
        Text('最近使用').fontSize(12).fontColor(ThunderbirdTheme.onSurfaceVariant)
        List({ space: 6 }) {
          ForEach(this.availableRecentRecipients(), (address: string) => {
            ListItem() {
              Button(address)
                .height(34).fontSize(12).fontColor(ThunderbirdTheme.onPrimaryContainer)
                .backgroundColor(ThunderbirdTheme.primaryContainer)
                .borderRadius(ThunderbirdTheme.pillRadius)
                .padding({ left: 12, right: 12 })
                .onClick(() => this.selectRecentRecipient(address))
            }
          }, (address: string) => address)
        }
        .layoutWeight(1).height(38).listDirection(Axis.Horizontal).scrollBar(BarState.Off)
      }
      .width('100%').height(48).padding({ left: 16, right: 12 })
      .backgroundColor(ThunderbirdTheme.surfaceLow)
      .border({ width: { bottom: 1 }, color: ThunderbirdTheme.outlineVariant })
    }
  }

  build() {
    Column() {
      Row() {
        Button() {
          Image($r('app.media.ic_close')).width(23).height(23).objectFit(ImageFit.Contain)
        }
          .width(48).height(48).backgroundColor(Color.Transparent).onClick(() => this.close())
        Text('写邮件').layoutWeight(1).fontSize(20).fontWeight(FontWeight.Bold)
          .fontColor(ThunderbirdTheme.onSurface)
        Row() {}.width(48).height(48)
      }
      .width('100%').height(56).padding({ left: 4, right: 8 })
      .backgroundColor(ThunderbirdTheme.surfaceLowest)

      Column() {
        Row() {
          this.fieldLabel('发件人')
          Column({ space: 2 }) {
            Text(this.currentAccount()?.displayName ?? '邮箱账户').fontSize(14).fontWeight(FontWeight.Medium)
              .fontColor(ThunderbirdTheme.onSurface).maxLines(1)
            Text(this.currentAccount()?.email ?? '').fontSize(12)
              .fontColor(ThunderbirdTheme.onSurfaceVariant).maxLines(1)
          }.layoutWeight(1).alignItems(HorizontalAlign.Start)
          Image($r('app.media.ic_chevron_down')).width(20).height(20).objectFit(ImageFit.Contain)
        }
        .width('100%').height(56).padding({ left: 16, right: 16 })
        .border({ width: { bottom: 1 }, color: ThunderbirdTheme.outlineVariant })
        .bindMenu(this.accountMenuItems(), { placement: Placement.BottomRight, enableArrow: true })

        Row() {
          this.fieldLabel('收件人')
          this.recipientEditor('to', '输入邮箱，回车确认', 15)
          Button() {
            Image(this.showCcBcc ? $r('app.media.ic_chevron_up') : $r('app.media.ic_chevron_down'))
              .width(20).height(20).objectFit(ImageFit.Contain).fillColor(ThunderbirdTheme.primary)
          }
          .width(44).height(44).backgroundColor(Color.Transparent)
          .onClick(() => this.showCcBcc = !this.showCcBcc)
        }
        .width('100%').padding({ left: 16, right: 12, top: 4, bottom: 4 })
        .alignItems(VerticalAlign.Top)
        .border({ width: { bottom: 1 }, color: ThunderbirdTheme.outlineVariant })

        this.recentRecipientPicker('to')

        if (this.showCcBcc) {
          Row() {
            this.fieldLabel('抄送')
            this.recipientEditor('cc', '输入抄送邮箱，回车确认', 14)
          }
          .width('100%').padding({ left: 16, right: 16, top: 4, bottom: 4 })
          .alignItems(VerticalAlign.Top)
          this.recentRecipientPicker('cc')
          Row() {
            this.fieldLabel('密送')
            this.recipientEditor('bcc', '输入密送邮箱，回车确认', 14)
          }
          .width('100%').padding({ left: 16, right: 16, top: 4, bottom: 4 })
          .alignItems(VerticalAlign.Top)
          .border({ width: { bottom: 1 }, color: ThunderbirdTheme.outlineVariant })
          this.recentRecipientPicker('bcc')
        }

        Row() {
          this.fieldLabel('主题')
          TextInput({ placeholder: '主题', text: this.subject })
            .layoutWeight(1).height(52).fontSize(15).backgroundColor(Color.Transparent)
            .onChange((value: string) => {
              this.subject = value;
              this.scheduleAutoSave();
            })
            .onFocus(() => this.activeRecipientField = '')
        }
        .width('100%').height(54).padding({ left: 16, right: 16 })
        .border({ width: { bottom: 1 }, color: ThunderbirdTheme.outlineVariant })

        if (this.attachments.length > 0) {
          List({ space: 2 }) {
            ForEach(this.attachments, (attachment: MailAttachment) => {
              ListItem() {
                Row({ space: 10 }) {
                  Image(attachment.mimeType.startsWith('image/') ? $r('app.media.ic_image') :
                    $r('app.media.ic_attachment')).width(20).height(20).objectFit(ImageFit.Contain)
                    .fillColor(ThunderbirdTheme.primary)
                  Text(attachment.name).layoutWeight(1).fontSize(13).fontColor(ThunderbirdTheme.onSurface)
                    .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
                  Button() {
                    Image($r('app.media.ic_close')).width(18).height(18).objectFit(ImageFit.Contain)
                  }
                  .width(44).height(44).backgroundColor(Color.Transparent).borderRadius(22)
                  .onClick(() => this.removeAttachment(attachment.id))
                }
                .width('100%').height(52).padding({ left: 18, right: 6 })
                .backgroundColor(ThunderbirdTheme.surfaceContainer)
              }
            }, (attachment: MailAttachment) => attachment.id)
          }.width('100%').height(Math.min(this.attachments.length * 54, 162)).scrollBar(BarState.Off)
        }

        TextArea({ placeholder: '撰写邮件内容…', text: this.body })
          .width('100%').layoutWeight(1).fontSize(16).lineHeight(25)
          .fontColor(ThunderbirdTheme.onSurface).backgroundColor(ThunderbirdTheme.surfaceLowest)
          .padding({ left: 18, right: 18, top: 16, bottom: 16 })
          .onChange((value: string) => {
            this.body = value;
            this.scheduleAutoSave();
          })
          .onFocus(() => this.activeRecipientField = '')

        if (this.showFormatToolbar) {
          Row({ space: 6 }) {
            Button('粗体').height(44).fontSize(12).borderRadius(ThunderbirdTheme.controlRadius)
              .backgroundColor(ThunderbirdTheme.primaryContainer).fontColor(ThunderbirdTheme.primary)
              .onClick(() => this.insertFormatting('**', '**'))
            Button('斜体').height(44).fontSize(12).borderRadius(ThunderbirdTheme.controlRadius)
              .backgroundColor(ThunderbirdTheme.primaryContainer).fontColor(ThunderbirdTheme.primary)
              .onClick(() => this.insertFormatting('_', '_'))
            Button('引用').height(44).fontSize(12).borderRadius(ThunderbirdTheme.controlRadius)
              .backgroundColor(ThunderbirdTheme.primaryContainer).fontColor(ThunderbirdTheme.primary)
              .onClick(() => this.insertFormatting('> ', ''))
            Button('列表').height(44).fontSize(12).borderRadius(ThunderbirdTheme.controlRadius)
              .backgroundColor(ThunderbirdTheme.primaryContainer).fontColor(ThunderbirdTheme.primary)
              .onClick(() => this.insertFormatting('- ', ''))
          }
          .width('100%').height(56).padding({ left: 10, right: 10 })
          .backgroundColor(ThunderbirdTheme.surfaceLow)
          .border({ width: { top: 1 }, color: ThunderbirdTheme.outlineVariant })
        }

        Column() {
          Row() {
            Text(this.requestReadReceipt ? `阅读回执 · ${this.autoSaveText}` : this.autoSaveText)
              .layoutWeight(1).fontSize(12).fontColor(this.requestReadReceipt ?
                ThunderbirdTheme.primary : ThunderbirdTheme.onSurfaceVariant)
              .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          .width('100%').height(24).padding({ left: 16, right: 16 })

          Row() {
            this.bottomTool($r('app.media.ic_attachment'), () => this.selectAttachments())
            this.bottomTool($r('app.media.ic_image'), () => this.selectImages())
            this.bottomTool($r('app.media.ic_format'), () => this.showFormatToolbar = !this.showFormatToolbar)
            Blank()
            Button() {
              if (this.isSending) {
                LoadingProgress().width(20).height(20).color(ThunderbirdTheme.onPrimary)
              } else {
                Row({ space: 6 }) {
                  Image($r('app.media.ic_send')).width(18).height(18).objectFit(ImageFit.Contain)
                    .fillColor(ThunderbirdTheme.onPrimary)
                  Text('发送').fontSize(13).fontWeight(FontWeight.Bold).fontColor(ThunderbirdTheme.onPrimary)
                }
              }
            }
            .width(84).height(44).borderRadius(ThunderbirdTheme.controlRadius)
            .backgroundColor(ThunderbirdTheme.primary).enabled(!this.isSending).onClick(() => this.send())
            Button() {
              Image($r('app.media.ic_more')).width(21).height(21).objectFit(ImageFit.Contain)
            }
            .width(44).height(44).backgroundColor(Color.Transparent).borderRadius(22)
            .bindMenu(this.composeMoreMenuItems(), { placement: Placement.TopRight, enableArrow: true })
          }
          .width('100%').height(56).padding({ left: 4, right: 6 })
        }
        .width('100%').height(80)
        .border({ width: { top: 1 }, color: ThunderbirdTheme.outlineVariant })
      }
      .layoutWeight(1).width('100%')
      .backgroundColor(ThunderbirdTheme.surfaceLowest)
    }
    .width('100%').height('100%').backgroundColor(ThunderbirdTheme.surfaceLowest)
  }
}
