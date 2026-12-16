import { act } from '@testing-library/react';

import { fireEvent, render, screen } from 'mastodon/test_helpers';

import {
  dismissUpdateNotice,
  resetAppUpdateForTests,
  showUpdateNotice,
} from '../app_update';
import { PwaBanners } from '../components/pwa_banners';
import type { InstallMode } from '../install_prompt';

const installState: { mode: InstallMode; start: ReturnType<typeof vi.fn> } = {
  mode: 'ios',
  start: vi.fn(() => Promise.resolve()),
};

vi.mock('../use_install', () => ({
  useInstallMode: () => installState.mode,
  useStartInstall: () => installState.start,
}));

vi.mock('../use_record_install', () => ({
  useRecordInstall: () => undefined,
}));

const openNotificationSettings = vi.fn();

vi.mock('mastodon/utils/notification_settings_link', () => ({
  openNotificationSettings: () => {
    openNotificationSettings();
  },
}));

let standalone = false;

vi.mock('mastodon/utils/display_mode', () => ({
  isStandaloneDisplay: () => standalone,
}));

const secondVisit = () => {
  localStorage.setItem('lw:pwa:visits', '1');
  sessionStorage.clear();
};

beforeEach(() => {
  localStorage.clear();
  sessionStorage.clear();
  resetAppUpdateForTests();
  installState.mode = 'ios';
  installState.start = vi.fn(() => Promise.resolve());
  standalone = false;
});

describe('<PwaBanners />', () => {
  it('shows nothing on the first visit', () => {
    render(<PwaBanners />);

    expect(screen.queryByRole('status')).toBeNull();
  });

  it('does not offer to install the app on later visits', () => {
    secondVisit();
    render(<PwaBanners />);

    expect(screen.queryByRole('status')).toBeNull();
    expect(installState.start).not.toHaveBeenCalled();
  });

  it('shows nothing when the app is already installed', () => {
    secondVisit();
    installState.mode = 'installed';
    render(<PwaBanners />);

    expect(screen.queryByRole('status')).toBeNull();
  });

  it('shows the update notice until it is dismissed', () => {
    secondVisit();
    render(<PwaBanners />);

    act(() => {
      showUpdateNotice('bbbb');
    });

    expect(screen.getByText('A new version is available')).toBeTruthy();

    act(() => {
      dismissUpdateNotice();
    });

    expect(screen.queryByRole('status')).toBeNull();
  });

  it('nudges an installed app to turn on notifications', () => {
    standalone = true;
    installState.mode = 'installed';
    Object.assign(window, { PushManager: {} });
    Object.defineProperty(navigator, 'serviceWorker', {
      configurable: true,
      value: {},
    });
    vi.stubGlobal('Notification', { permission: 'default' });

    render(<PwaBanners />);

    expect(screen.getByText('Turn on notifications')).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: 'Settings' }));
    expect(openNotificationSettings).toHaveBeenCalledTimes(1);
    expect(screen.queryByText('Turn on notifications')).toBeNull();
    expect(localStorage.getItem('lw:pwa:push-hint-dismissed')).toBe('1');

    vi.unstubAllGlobals();
  });
});
