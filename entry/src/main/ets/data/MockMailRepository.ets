import { CredentialVault, MemoryCredentialVault } from '../security/CredentialVault';
import { DraftMessage, EmailAccount, MailAddress, MailAttachment, MailFolder,
  MailMessage } from '../model/MailModels';
import { MailRepository } from './MailRepository';

export class MockMailRepository implements MailRepository {
  private static instance: MockMailRepository = new MockMailRepository();
  private vault: CredentialVault = new MemoryCredentialVault();
  private accounts: EmailAccount[] = [];
  private messages: MailMessage[] = [];
  private attachments: Map<string, MailAttachment[]> = new Map<string, MailAttachment[]>();
  private settings: Map<string, string> = new Map<string, string>();

  private constructor() {
  }

  static shared(): MockMailRepository {
    return MockMailRepository.instance;
  }

  async listAccounts(): Promise<EmailAccount[]> {
    return this.accounts.slice();
  }

  async listMessages(accountId: string, folder: MailFolder): Promise<MailMessage[]> {
    return this.messages.filter((message: MailMessage) =>
      message.folder === folder && (accountId === 'all' || message.accountId === accountId));
  }

  async listStarredMessages(accountId: string): Promise<MailMessage[]> {
    return this.messages.filter((message: MailMessage) =>
      message.isStarred && (accountId === 'all' || message.accountId === accountId));
  }

  async getMessage(messageId: string): Promise<MailMessage | undefined> {
    return this.messages.find((message: MailMessage) => message.id === messageId);
  }

  async getDraft(messageId: string): Promise<DraftMessage | undefined> {
    const message: MailMessage | undefined = await this.getMessage(messageId);
    if (!message || message.folder !== MailFolder.DRAFTS) {
      return undefined;
    }
    return new DraftMessage(message.accountId,
      message.recipients.map((address: MailAddress) => address.address).join(', '), '',
      message.subject, message.plainBody, '', message.id, await this.listAttachments(message.id));
  }

  async listAttachments(messageId: string): Promise<MailAttachment[]> {
    return (this.attachments.get(messageId) ?? []).slice();
  }

  async addAccount(account: EmailAccount, secret: string): Promise<void> {
    account.credentialRef = await this.vault.save(account.id, secret);
    this.accounts.push(account);
  }

  async removeAccount(accountId: string): Promise<void> {
    const account: EmailAccount | undefined = this.accounts.find((item: EmailAccount) => item.id === accountId);
    if (account && account.credentialRef.length > 0) {
      await this.vault.remove(account.credentialRef);
    }
    this.accounts = this.accounts.filter((item: EmailAccount) => item.id !== accountId);
    this.messages = this.messages.filter((item: MailMessage) => item.accountId !== accountId);
  }

  async setAccountSyncEnabled(accountId: string, enabled: boolean): Promise<void> {
    const account: EmailAccount | undefined = this.accounts.find((item: EmailAccount) => item.id === accountId);
    if (account) {
      account.syncEnabled = enabled;
    }
  }

  async getSetting(key: string, defaultValue: string): Promise<string> {
    return this.settings.get(key) ?? defaultValue;
  }

  async setSetting(key: string, value: string): Promise<void> {
    this.settings.set(key, value);
  }

  async markRead(messageId: string): Promise<void> {
    const message: MailMessage | undefined = await this.getMessage(messageId);
    if (message) {
      message.isRead = true;
    }
  }

  async toggleRead(messageId: string): Promise<void> {
    const message: MailMessage | undefined = await this.getMessage(messageId);
    if (message) {
      message.isRead = !message.isRead;
    }
  }

  async toggleStar(messageId: string): Promise<void> {
    const message: MailMessage | undefined = await this.getMessage(messageId);
    if (message) {
      message.isStarred = !message.isStarred;
    }
  }

  async moveMessages(messageIds: string[], folder: MailFolder): Promise<void> {
    this.messages.forEach((message: MailMessage) => {
      if (messageIds.includes(message.id)) {
        message.folder = folder;
      }
    });
  }

  async deleteMessages(messageIds: string[]): Promise<void> {
    this.messages.forEach((message: MailMessage) => {
      if (messageIds.includes(message.id)) {
        message.folder = MailFolder.TRASH;
      }
    });
  }

  async saveDraft(draft: DraftMessage): Promise<string> {
    const account: EmailAccount | undefined = this.accounts.find((item: EmailAccount) => item.id === draft.accountId);
    if (!account) {
      throw new Error('请选择发件账户');
    }
    const messageId: string = draft.id.length > 0 ? draft.id : `draft_${Date.now()}`;
    this.messages = this.messages.filter((message: MailMessage) => message.id !== messageId);
    this.messages.unshift(new MailMessage(messageId, account.id, MailFolder.DRAFTS,
      new MailAddress(account.displayName, account.email), [new MailAddress('', draft.to)],
      draft.subject, draft.body, draft.body, '刚刚', true, false, draft.attachments.length > 0));
    this.attachments.set(messageId, draft.attachments.slice());
    return messageId;
  }

  async deleteDraft(messageId: string): Promise<void> {
    this.messages = this.messages.filter((message: MailMessage) =>
      message.id !== messageId || message.folder !== MailFolder.DRAFTS);
    this.attachments.delete(messageId);
  }

  async send(draft: DraftMessage): Promise<void> {
    const account: EmailAccount | undefined = this.accounts.find((item: EmailAccount) => item.id === draft.accountId);
    if (!account) {
      throw new Error('请选择发件账户');
    }
    const messageId: string = `sent_${Date.now()}`;
    this.messages.unshift(new MailMessage(messageId, account.id, MailFolder.SENT,
      new MailAddress(account.displayName, account.email), [new MailAddress('', draft.to)],
      draft.subject, draft.body, draft.body, '刚刚', true, false, draft.attachments.length > 0));
    this.attachments.set(messageId, draft.attachments.slice());
    if (draft.id.length > 0) {
      this.messages = this.messages.filter((message: MailMessage) => message.id !== draft.id);
    }
  }
}
