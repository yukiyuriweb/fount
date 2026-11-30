export default {
  getItemSync(key: string): string | null {
    return typeof window === 'undefined' ? null : window.localStorage.getItem(`fount:${key}`);
  },

  setItemSync(key: string, value: string): void {
    window.localStorage.setItem(`fount:${key}`, value);
  },
};
