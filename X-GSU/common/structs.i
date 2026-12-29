.ifndef ::__STRUCTS_DEFINED__
::__STRUCTS_DEFINED__ = 1   

.struct vector2
      xPos  .word
      yPos  .word
   .endstruct

.struct vector3
      xPos  .word
      yPos  .word
      zPos  .word
   .endstruct   

   .struct vector4
      xPos .word
      yPos .word
      zPos .word
      wPos .word
   .endstruct   

   .struct matrix4
      aVector .tag vector4
      bVector .tag vector4
      cVector .tag vector4
      dVector .tag vector4
   .endstruct   

   .struct polygon
      v1 .tag vector3
      v2 .tag vector3
      v3 .tag vector3
   .endstruct

   .struct camera
      eye .tag vector3
      lookAt .tag vector3
      up .tag vector3
   .endstruct

   .struct iso_camera
      yaw      .word
      sin_yaw  .word
      cos_yaw  .word
      center_x .word
      center_y .word
      cam_x    .word
      cam_z    .word
   .endstruct

   .struct iso_basis
      sx .tag vector2
      sz .tag vector2
      sy .tag vector2
   .endstruct
.struct gsu_stack
	entries  .res $800 ; 2048 Bytes of stack
	.endstruct

.struct rnc_header
   uncompressed_size .res 4
   compressed_size   .res 4
   pack_chunks       .res 2
.endstruct  

.struct rncbuffer
   bank .res 2 ; bank of data
   address .res 2 ; next address to read
   index .res 4 ; index within larger bytestream
   size .res 4 ; size of bytestream
   word  .res 2 ; current bits in the buffer. 
   count .res 2 ; number of biuts remaining in buffer
.endstruct

.struct node
   depth .res 2
   encoding .res 2
.endstruct

.struct hufftree
    nodeCount .res 2; ; +0
    nodes .res 32* .sizeof(node); ; +4
.endstruct

RNC_STATE_INIT_CHUNK    = 0
RNC_STATE_READ_LITERAL  = 1
RNC_STATE_COPY_LITERALS = 2
RNC_STATE_READ_MATCH    = 3
RNC_STATE_COPY_MATCH    = 4

.struct rnc_stream_state
   subchunks      .res 2 ; remaining subchunks in current Huffman chunk
   literal_length .res 2 ; remaining raw literal bytes to copy
   pending_offset .res 2 ; active LZ77 back-reference offset (1-based)
   pending_count  .res 2 ; remaining LZ77 back-reference bytes to copy
   out_index      .res 2 ; write cursor offset within circular buffer [0..buf_size)
   out_counter    .res 2 ; remaining uncompressed bytes in stream (low 16 bits)
   out_counter_hi .res 2 ; remaining uncompressed bytes in stream (high 16 bits)
   buf_base       .res 2 ; base address of circular lookback buffer in GSURAM
   buf_size       .res 2 ; circular lookback buffer size (e.g. $4000 or 2*$1800)
   state          .res 2 ; resumable FSM state (RNC_STATE_*)
.endstruct


.endif   