# IconButton

44pt target even with an 18px glyph. A count renders as a numeral — state is never colour alone.
Disabled dims to `--disabled-opacity`, the same as `Button`; a transparent button has nothing else to grey out.

```jsx
<IconButton symbol="flag" label="Marks" count={3} tone="flag" />
```

## Props

| Prop | Type | Notes |
|---|---|---|
| `symbol` | `string` | SF Symbol name |
| `label` | `string` | accessible label, required |
| `count` | `number` | renders a numeral, not a bare dot |
| `tone` | `"ink"|"flag"|"gap"|"error"` |  |
| `disabled` | `boolean` | dims to `--disabled-opacity`; e.g. Export while Review is still opening |
