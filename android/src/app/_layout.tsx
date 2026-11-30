import { DarkTheme, DefaultTheme, Stack, ThemeProvider } from 'expo-router';
import { StatusBar } from 'expo-status-bar';
import { useColorScheme } from 'react-native';

import { UpdatePrompt } from '@/components/UpdatePrompt';
import { SnapshotProvider } from '@/lib/snapshot';

export default function RootLayout() {
  const scheme = useColorScheme();
  return (
    <ThemeProvider value={scheme === 'dark' ? DarkTheme : DefaultTheme}>
      <SnapshotProvider>
        <Stack>
          <Stack.Screen name="(tabs)" options={{ headerShown: false }} />
        </Stack>
        <StatusBar style="auto" />
        {process.env.EXPO_OS !== 'web' && <UpdatePrompt />}
      </SnapshotProvider>
    </ThemeProvider>
  );
}
