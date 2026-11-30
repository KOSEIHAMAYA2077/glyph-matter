import { describe, expect, it } from 'vitest';
// @ts-ignore Plain Node ESM module with pure helper export
import { computeTextDelta } from '../../tools/file-watch-bridge.mjs';

describe('computeTextDelta', () => {
  it('extracts appended text cleanly', () => {
    expect(computeTextDelta('今日のメモ\n', '今日のメモ\nクラゲが浮かぶ')).toBe('クラゲが浮かぶ');
  });

  it('extracts mid-file insertion without re-sending surrounding text', () => {
    expect(computeTextDelta('はじめと終わり', 'はじめと中間とおわり終わり')).toBe('中間とおわり');
    expect(computeTextDelta('alpha omega', 'alpha beta omega')).toBe('beta ');
  });

  it('returns empty string on pure deletion or identical text', () => {
    expect(computeTextDelta('同じ文章', '同じ文章')).toBe('');
    expect(computeTextDelta('長い文章を少し削る', '長い文章を削る')).toBe('');
  });
});
