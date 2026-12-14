// The local-light atlas also carries confidence into the next frame.
// Lighting reads all eight bits as linear visibility. Give confidence the
// two low bits so a change of history length moves lighting by at most 3/255.
// Reverse these bits in the dark half so stable black/white stay exact.
// The separate, transient Poisson input still uses its native sqrt encoding.
uint shadowHistory(float visibility, uint confidence)
{
    uint level = uint(mad(63.0f, saturate(visibility), 0.5f));
    return (level << 2u) | (min(confidence, 3u) ^ (level < 32u ? 3u : 0u));
}

float shadowVisibility(uint value)
{
    return float(value >> 2u) * (1.0f / 63.0f);
}

float shadowConfidence(uint value)
{
    return float((value & 3u) ^ (value < 128u ? 3u : 0u));
}
