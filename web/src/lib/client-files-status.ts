export type ClientFilesStatus = 'not_sent' | 'waiting' | 'used' | 'reviewed';

export const CLIENT_FILES_LABEL: Record<ClientFilesStatus, string> = {
  not_sent: 'Files not sent yet',
  waiting: 'Files sent and waiting for you',
  used: 'Files used',
  reviewed: 'Files reviewed',
};
