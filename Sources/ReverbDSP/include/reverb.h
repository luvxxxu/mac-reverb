#ifndef ULLIM_REVERB_H
#define ULLIM_REVERB_H

#include <CoreAudio/CoreAudioTypes.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct Reverb Reverb;

/// 리버브 인스턴스를 만든다. 모든 버퍼는 여기서 미리 할당된다.
Reverb *reverb_create(double sampleRate);
void reverb_destroy(Reverb *rv);

/// 파라미터 설정 (아무 스레드에서나 호출 가능).
///  mix        0...1   원음 ↔ 잔향 비율
///  decaySec   0.2...20 잔향 시간(RT60, 초)
///  size       0.4...2.0 공간 크기
///  dampingHz  500...20000 고음 흡수 컷오프 (낮을수록 어둡고 먼 느낌)
///  predelayMs 0...250 첫 반사까지의 지연
void reverb_set_params(Reverb *rv, float mix, float decaySec, float size,
                       float dampingHz, float predelayMs);

/// HAL IOProc 에서 그대로 호출한다. 입력의 마지막 버퍼(탭)를 읽어
/// 리버브를 건 스테레오 신호를 출력 버퍼에 쓴다. 실시간 안전.
void reverb_render(Reverb *rv, const AudioBufferList *input, AudioBufferList *output);

/// 마지막으로 읽은 이후의 입력/출력 피크(0...1+). 읽으면 초기화된다.
float reverb_take_input_peak(Reverb *rv);
float reverb_take_output_peak(Reverb *rv);

/// 지금까지 처리한 프레임 수.
unsigned long long reverb_frames_processed(Reverb *rv);

#ifdef __cplusplus
}
#endif

#endif
