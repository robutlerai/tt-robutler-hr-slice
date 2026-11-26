// Generated from exp2_q15_64.hex (sha256 a88da134649ae7a13b5ea50a0e39bc7f865d89ab1b0fd8237212cfbe1fadbd7e).
// DO NOT EDIT: the EXP2 table of the hr.slice/1 interface specification (4.5) is part of the interface and the
// RTL must embed exactly the published values. The table file beside it holds the same values.
`default_nettype none

// EXP2[j] = round(32768 * 2^(-j/64)), j = 0..63, as a combinational lookup.
module hr_exp2 (
    input  wire [5:0]  j,
    output reg  [15:0] v
);
  always @(*) begin
    case (j)
      6'd0: v = 16'h8000;
      6'd1: v = 16'h7e9f;
      6'd2: v = 16'h7d42;
      6'd3: v = 16'h7be8;
      6'd4: v = 16'h7a93;
      6'd5: v = 16'h7941;
      6'd6: v = 16'h77f2;
      6'd7: v = 16'h76a8;
      6'd8: v = 16'h7560;
      6'd9: v = 16'h741d;
      6'd10: v = 16'h72dd;
      6'd11: v = 16'h71a0;
      6'd12: v = 16'h7066;
      6'd13: v = 16'h6f30;
      6'd14: v = 16'h6dfe;
      6'd15: v = 16'h6ccf;
      6'd16: v = 16'h6ba2;
      6'd17: v = 16'h6a7a;
      6'd18: v = 16'h6954;
      6'd19: v = 16'h6832;
      6'd20: v = 16'h6712;
      6'd21: v = 16'h65f6;
      6'd22: v = 16'h64dd;
      6'd23: v = 16'h63c7;
      6'd24: v = 16'h62b4;
      6'd25: v = 16'h61a3;
      6'd26: v = 16'h6096;
      6'd27: v = 16'h5f8c;
      6'd28: v = 16'h5e84;
      6'd29: v = 16'h5d80;
      6'd30: v = 16'h5c7e;
      6'd31: v = 16'h5b7f;
      6'd32: v = 16'h5a82;
      6'd33: v = 16'h5989;
      6'd34: v = 16'h5892;
      6'd35: v = 16'h579e;
      6'd36: v = 16'h56ac;
      6'd37: v = 16'h55bd;
      6'd38: v = 16'h54d1;
      6'd39: v = 16'h53e7;
      6'd40: v = 16'h52ff;
      6'd41: v = 16'h521b;
      6'd42: v = 16'h5138;
      6'd43: v = 16'h5058;
      6'd44: v = 16'h4f7b;
      6'd45: v = 16'h4e9f;
      6'd46: v = 16'h4dc7;
      6'd47: v = 16'h4cf0;
      6'd48: v = 16'h4c1c;
      6'd49: v = 16'h4b4a;
      6'd50: v = 16'h4a7a;
      6'd51: v = 16'h49ad;
      6'd52: v = 16'h48e2;
      6'd53: v = 16'h4819;
      6'd54: v = 16'h4752;
      6'd55: v = 16'h468d;
      6'd56: v = 16'h45cb;
      6'd57: v = 16'h450a;
      6'd58: v = 16'h444c;
      6'd59: v = 16'h4390;
      6'd60: v = 16'h42d5;
      6'd61: v = 16'h421d;
      6'd62: v = 16'h4167;
      6'd63: v = 16'h40b2;
      default: v = 16'h0000;
    endcase
  end
endmodule
