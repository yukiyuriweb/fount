import * as Updates from 'expo-updates';
import { useEffect, useEffectEvent, useRef, useState } from 'react';
import { Alert, AppState } from 'react-native';

export function UpdatePrompt() {
  const {
    downloadedUpdate, isChecking, isDownloading, isRestarting,
    isStartupProcedureRunning, isUpdatePending,
  } = Updates.useUpdates();
  const [appState, setAppState] = useState(() => AppState.currentState);
  const checkingOnResume = useRef(false);
  const dialogOpen = useRef(false);
  const offeredUpdate = useRef<string | undefined>(undefined);
  const busy = isStartupProcedureRunning || isChecking || isDownloading || isRestarting;

  const checkOnResume = useEffectEvent(async () => {
    if (busy || checkingOnResume.current || dialogOpen.current) return;

    checkingOnResume.current = true;
    try {
      const result = await Updates.checkForUpdateAsync();
      if (result.isRollBackToEmbedded || (result.isAvailable &&
          (!isUpdatePending || result.manifest.id !== downloadedUpdate?.updateId))) {
        await Updates.fetchUpdateAsync();
      }
    } catch (error) {
      console.warn('Could not check for or download an app update', error);
    } finally {
      checkingOnResume.current = false;
    }
  });

  useEffect(() => {
    if (!Updates.isEnabled) return;

    // Expo already checks at startup. Only check on a return to the foreground.
    let previous = AppState.currentState;
    const subscription = AppState.addEventListener('change', (next) => {
      if (next === 'active' && (previous === 'background' || previous === 'inactive')) {
        void checkOnResume();
      }
      previous = next;
      setAppState(next);
    });
    return () => subscription.remove();
  }, []);

  const updateKey = downloadedUpdate &&
    (downloadedUpdate.updateId ?? `rollback:${downloadedUpdate.createdAt.getTime()}`);

  useEffect(() => {
    if (!Updates.isEnabled || appState !== 'active' || busy || !isUpdatePending ||
        !updateKey || offeredUpdate.current === updateKey || dialogOpen.current) return;

    offeredUpdate.current = updateKey;
    dialogOpen.current = true;
    Alert.alert('更新の準備ができました', 'Fountを再起動すると、新しいバージョンが適用されます。', [
      {
        text: 'あとで',
        style: 'cancel',
        onPress: () => { dialogOpen.current = false; },
      },
      {
        text: '今すぐ再起動',
        onPress: () => {
          void Updates.reloadAsync().catch((error) => {
            dialogOpen.current = false;
            offeredUpdate.current = undefined;
            console.warn('Could not reload Fount with the downloaded update', error);
            Alert.alert('再起動できませんでした', 'アプリを閉じてから開き直すと、更新を適用できます。');
          });
        },
      },
    ]);
  }, [appState, busy, isUpdatePending, updateKey]);

  return null;
}
