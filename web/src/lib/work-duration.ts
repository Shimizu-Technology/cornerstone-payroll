/** Round finished work to the nearest minute. Timers and whole-minute break fields round down. */
export function workDurationParts(seconds: number, roundDown = false) {
  const magnitude = Math.abs(seconds) / 60;
  const totalMinutes = roundDown ? Math.floor(magnitude) : Math.round(magnitude);
  return {
    negative: seconds < 0 && totalMinutes > 0,
    hours: Math.floor(totalMinutes / 60),
    minutes: totalMinutes % 60,
  };
}
