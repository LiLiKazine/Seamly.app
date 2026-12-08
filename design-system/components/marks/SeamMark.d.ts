export interface SeamMarkProps {
  kind?: "confident"|"flagged";
  /** position down the sheet */
  atPct?: number;
  style?: React.CSSProperties;
}
export declare function SeamMark(props: SeamMarkProps): JSX.Element;
