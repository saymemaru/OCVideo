namespace OCVideoConverter;

/// <summary>
/// OCV (OpenComputers Video) file format constants and helpers.
/// 
/// Binary layout:
///   [0..3]   Magic: "OCV1" (4 bytes)
///   [4..5]   Width: uint16 LE (2 bytes)
///   [6..7]   Height: uint16 LE (2 bytes)
///   [8..11]  FrameCount: uint32 LE (4 bytes)
///   [12..13] FPS: uint16 LE (2 bytes)
///   [14..]   FrameData: raw RGB24 pixels, width*height*3 bytes per frame
///   
/// Total header: 14 bytes.
/// File size = 14 + frameCount * width * height * 3
/// </summary>
public static class OcvFormat
{
    public const string Magic = "OCV1";
    public const int HeaderSize = 14; // 4 + 2 + 2 + 4 + 2

    /// <summary>
    /// Writes an OCV header to the given binary writer.
    /// </summary>
    public static void WriteHeader(BinaryWriter w, ushort width, ushort height, uint frameCount, ushort fps)
    {
        w.Write(Magic.ToCharArray());       // 4 bytes
        w.Write(width);                      // 2 bytes LE
        w.Write(height);                     // 2 bytes LE
        w.Write(frameCount);                 // 4 bytes LE
        w.Write(fps);                        // 2 bytes LE
    }

    /// <summary>
    /// Parses the frame count from total raw data size.
    /// </summary>
    public static uint FrameCountFromDataSize(long dataSize, int width, int height)
    {
        int bytesPerFrame = width * height * 3;
        if (bytesPerFrame <= 0) return 0;
        return (uint)(dataSize / bytesPerFrame);
    }
}
